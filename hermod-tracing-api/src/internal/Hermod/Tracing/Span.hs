{-# LANGUAGE BangPatterns        #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Begin\/end span tracing for @hermod-tracing@.
--
-- Each 'withSpan' emits a 'SpanBegin' and exactly one matching end
-- event. The 'Maybe SpanError' field on the end says how the span
-- ended: with success ('Nothing'), or an exception ('Just').
--
-- The pairing holds where the events are emitted. Asynchronous
-- exceptions are masked around both emissions and enabled only while
-- the action runs, as in 'Control.Exception.bracket'; an exception that
-- ends the action is rethrown unchanged after the end event. One gap
-- remains: an emission that blocks (a backend applying back-pressure)
-- can still be interrupted, and an end event interrupted there is lost.
--
-- Downstream, begin and end are separate namespaces: a severity filter,
-- a frequency limiter or a backend selection can drop one without the
-- other. The end event repeats the span's name for that reason.
module Hermod.Tracing.Span
  ( SpanId (..)
  , SpanTrace (..)
  , SpanError (..)
  , withSpan
  , withSpanLazy
  ) where

import           Hermod.Tracing.Trace (traceWith)
import           Hermod.Tracing.Types
import           Hermod.Tracing.Types.ShowT (showT)

import           Control.DeepSeq (NFData, force)
-- 'throwIO' has to be the one from base. UnliftIO's wraps an asynchronous
-- exception in @SyncExceptionWrapper@, which 'System.Timeout.timeout' and
-- @async@'s @cancel@ and @link@ no longer recognise as their own.
import           Control.Exception (AsyncException (..), Exception, SomeAsyncException (..),
                   SomeException (..), displayException, evaluate, fromException, mask,
                   throwIO, try)
import           Control.Monad (void)
import           Data.Aeson (Object, ToJSON (toJSON), Value (String), object, (.=))
import           Data.Text (Text, pack)
import           Data.Typeable (cast, typeOf)
import           Data.Unique (hashUnique, newUnique)
import           Data.Word (Word64)
import           GHC.Clock (getMonotonicTimeNSec)
import           UnliftIO (MonadUnliftIO, withRunInIO)

-- | Process-unique span correlation id.
newtype SpanId = SpanId { unSpanId :: Word64 }
  deriving (Eq, Ord, Show)

-- | Why a span did not complete normally. @seException@ is @show . typeOf@
--   of the exception, prefixed with @"async:"@ for async exceptions; an
--   'AsyncException' is named by its constructor (@"async:ThreadKilled"@).
--   @seMessage@ is the exception's 'displayException'. It is lazy: it is
--   rendered only where a formatter asks for it, which 'forMachine' does
--   from 'DDetailed' on.
data SpanError = SpanError
  { seException :: !Text
  , seMessage   :: Text
  }
  deriving (Eq, Show)

instance ToJSON SpanError where
  toJSON :: SpanError -> Value
  toJSON (SpanError except message) = object 
    [ "exception" .= except
    , "message"   .= message ]

-- | A span event. Every 'SpanBegin' pairs with exactly one end event.
data SpanTrace
  = SpanBegin !SpanId !Text
  | SpanEnd   !SpanId !Text !Double !(Maybe SpanError)
  deriving (Show)

-- | Allocate a fresh span id. Unique within one run, not across restarts.
newSpanId :: IO SpanId
newSpanId = SpanId . fromIntegral . hashUnique <$> newUnique

-- | Run @action@ inside a span, forcing the result to NF. Lazy IO and
-- crash-on-force thunks are attributed to the span. An exception that
-- ends the action, synchronous or asynchronous, still produces a
-- 'SpanEnd' and is then rethrown unchanged.
{-# inlinable withSpan #-}
withSpan
  :: MonadUnliftIO m
  => NFData a
  => Trace m SpanTrace -> Text -> m a -> m a
withSpan = withSpanCore forceNF

-- | 'withSpan' without the NF force. For result types that are not 'NFData'.
{-# inlinable withSpanLazy #-}
withSpanLazy
  :: MonadUnliftIO m
  => Trace m SpanTrace -> Text -> m a -> m a
withSpanLazy = withSpanCore noForce

-- Internal
forceNF :: NFData a => a -> IO ()
forceNF = void . evaluate . force

noForce :: a -> IO ()
noForce _ = pure ()

-- The whole bracket runs masked; only the action (and the forcing of its
-- result) runs with the caller's masking state restored. That leaves no
-- point between the begin event, the action's outcome and the end event
-- at which an asynchronous exception could separate them.
--
-- The mask is the interruptible one on purpose: emitting can block (the
-- stdout backend's queue is bounded), and a thread blocked there must
-- stay killable.
--
-- The duration is the action's alone: the clock is read after the begin
-- event has been emitted and before the end event is.
{-# inlinable withSpanCore #-}
withSpanCore
  :: forall m a. ()
  => MonadUnliftIO m
  => (a -> IO ())
  -> Trace m SpanTrace
  -> Text
  -> m a
  -> m a
withSpanCore forceVal tr name action =
  withRunInIO $ \runInIO -> mask $ \restore -> do
    spanId <- newSpanId
    runInIO (traceWith tr (SpanBegin spanId name))
    !time_start <- getMonotonicTimeNSec
    result <- try @SomeException $ restore $ do
      a <- runInIO action
      forceVal a
      pure a
    !time_end <- getMonotonicTimeNSec
    let
      ms :: Double
      !ms = fromIntegral (time_end - time_start) / 1_000_000
      merr :: Maybe SpanError
      merr = either (Just . spanErrorFromException) (const Nothing) result
    runInIO (traceWith tr (SpanEnd spanId name ms merr))
    either throwIO pure result

spanErrorFromException :: SomeException -> SpanError
spanErrorFromException someExcept@(SomeException except) =
    SpanError exceptRendered (pack (displayException except))
  where
  exceptRendered :: Text
  exceptRendered
    | Just (SomeAsyncException inner) <- fromException @SomeAsyncException someExcept
    = "async:" <> asyncName inner
    | otherwise
    = pack (show (typeOf except))

  -- 'AsyncException' is a single type for four unrelated conditions, so
  -- its type name says nothing; name the constructor instead.
  asyncName :: Exception e => e -> Text
  asyncName inner = case cast inner of
    Just ThreadKilled  -> "ThreadKilled"
    Just UserInterrupt -> "UserInterrupt"
    Just StackOverflow -> "StackOverflow"
    Just HeapOverflow  -> "HeapOverflow"
    Nothing            -> pack (show (typeOf inner))

-- Formatting
instance LogFormatting SpanTrace where
  forMachine :: DetailLevel -> SpanTrace -> Object
  forMachine _ (SpanBegin sid name) = mconcat
    [ "event"   .= String "begin"
    , "span_id" .= unSpanId sid
    , "name"    .= name
    ]
  forMachine dtal (SpanEnd sid name ms merr) =
    machineEnd dtal sid name ms merr

  forHuman :: SpanTrace -> Text
  forHuman (SpanBegin sid name) =
    "Span begin [" <> showT (unSpanId sid) <> "] " <> name
  forHuman (SpanEnd sid name ms merr) =
    humanEnd sid name ms merr

-- The exception's text can be long and can quote the data that made the
-- action fail, so it is part of the error object only from 'DDetailed'
-- on; below that the object carries the exception's type alone.
machineEnd :: DetailLevel -> SpanId -> Text -> Double -> Maybe SpanError -> Object
machineEnd dtal sid name ms merr = mconcat $
  [ "event"       .= String "end"
  , "span_id"     .= unSpanId sid
  , "name"        .= name
  , "duration_ms" .= ms
  ] ++ maybe [] (\err -> [ "error" .= errorValue err ]) merr
  where
  errorValue :: SpanError -> Value
  errorValue err
    | dtal >= DDetailed = toJSON err
    | otherwise         = object [ "exception" .= seException err ]

humanEnd :: SpanId -> Text -> Double -> Maybe SpanError -> Text
humanEnd sid name ms merr = let 
  body :: Text
  body = "Span end   [" <> showT (unSpanId sid) <> "] " <> name
      <> " (" <> showT ms <> " ms)"
  in maybe body (\err -> body <> " ERROR " <> seException err) merr

-- MetaTrace
instance MetaTrace SpanTrace where
  namespaceFor :: SpanTrace -> Namespace SpanTrace
  namespaceFor SpanBegin{} = Namespace [] ["Span", "Begin"]
  namespaceFor SpanEnd{}   = Namespace [] ["Span", "End"]

  severityFor :: Namespace SpanTrace -> Maybe SpanTrace -> Maybe SeverityS
  severityFor (Namespace _ ["Span", "Begin"]) _ = Just Info
  severityFor (Namespace _ ["Span", "End"])   _ = Just Info
  severityFor _                               _ = Nothing

  documentFor :: Namespace SpanTrace -> Maybe Text
  documentFor (Namespace _ ["Span", "Begin"]) = Just
    "Start of a span: a span_id shared with the matching end event and the operation name."
  documentFor (Namespace _ ["Span", "End"]) = Just
    "End of a span. Carries duration in ms and, if the span failed, an error object: the exception's type, and from detail level DDetailed on its message."
  documentFor _ = 
    Nothing

  allNamespaces :: [Namespace SpanTrace]
  allNamespaces =
    [ Namespace [] ["Span", "Begin"]
    , Namespace [] ["Span", "End"]
    ]
