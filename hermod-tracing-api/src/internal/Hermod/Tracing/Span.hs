{-# LANGUAGE BangPatterns        #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Begin\/end span tracing for @hermod-tracing@, with nesting.
--
-- Each 'withSpan' emits a 'SpanBegin' and exactly one matching end
-- event. The 'Maybe SpanError' field on the end says how the span
-- ended: with success ('Nothing'), or an exception ('Just').
--
-- === Nesting
--
-- Spans form trees. Where a span attaches is decided by the 'SpanTracer'
-- it is opened on: on 'rootSpans' every span is a root, and 'withSpan'
-- hands its action a 'SpanTracer' on which every span is a child of the
-- one just opened.
--
-- > sync :: SpanTracer IO -> IO ()
-- > sync spans =
-- >   withSpan spans "sync" $ \inSync -> do
-- >     blocks <- withSpan_ inSync "fetch" fetchBlocks
-- >     withSpan_ inSync "apply" (applyBlocks blocks)
-- >
-- > main :: IO ()
-- > main = do
-- >   tr <- mkHermodTracer stdoutBackend forwardBackend Nothing ["Node"]
-- >   ...
-- >   sync (rootSpans tr)
--
-- Every event carries the span's whole 'SpanContext', the end event
-- included, so a tree can be rebuilt from end events alone.
--
-- === Threads
--
-- The context travels with the 'SpanTracer' value and with nothing else:
-- there is no span that is current for a thread, and no mutable state to
-- set or restore. Which thread opens a span does not matter, only which
-- 'SpanTracer' it is opened on. A forked thread's spans attach wherever
-- the handle passed to it points:
--
-- > withSpan spans "request" $ \inRequest -> do
-- >   _ <- forkIO $ withSpan_ inRequest "background-write" writeIt  -- child of "request"
-- >   _ <- forkIO $ withSpan_ spans     "cleanup"          cleanUp  -- sibling of "request"
-- >   ...
--
-- Pass 'rootSpans' to start a new tree instead. Threads given the same
-- handle open sibling spans, each with its own 'SpanId'.
--
-- A span measures and reports; it does not supervise the threads started
-- inside it:
--
-- * A parent does not wait for its children. If the action returns while
--   a forked child is still running, the parent's end event comes first.
--   Consumers have to accept a parent's end event before its child's.
--
-- * Exceptions do not cross threads. A child that fails in its own thread
--   records the error in its own end event; the parent ends with success.
--   A parent whose thread is killed ends with @async:ThreadKilled@, while
--   a child started with @forkIO@ keeps running.
--
-- * A captured handle does not expire. A long-lived worker given
--   @inRequest@ opens children of @request@ long after it has ended. Give
--   such workers 'rootSpans', or the handle of a span that lives as long
--   as they do.
--
-- For a parent that covers its children's lifetimes and failures, fork
-- them with the structured combinators of @async@ (@concurrently_@,
-- @withAsync@, @race@, @mapConcurrently@) inside the parent span:
--
-- > withSpan spans "sync" $ \inSync ->
-- >   concurrently_
-- >     (withSpan_ inSync "fetch-headers" fetchHeaders)
-- >     (withSpan_ inSync "fetch-bodies"  fetchBodies)
--
-- @concurrently_@ returns once both children have, and if one fails it
-- cancels the other and rethrows in the parent's thread. So both children
-- end before the parent, the parent's end event records the failure, and
-- cancelling the parent cancels the children. This works because a span
-- rethrows an asynchronous exception unchanged, so @async@ still
-- recognises its own cancellation.
--
-- Span ids come from one counter, updated atomically, so concurrent
-- threads never share one. Events from different threads interleave in
-- the output: rebuild the tree from @span_id@ and @parent_span_id@, not
-- from the order of the events. The mask 'withSpan' sets applies only to
-- its own thread; the action runs with the caller's masking state, which
-- threads it forks inherit as usual. 'currentSpan' gives the context, for
-- example to pass the @trace_id@ on to another process.
--
-- === Guarantees
--
-- The pairing of begin and end holds where the events are emitted.
-- Asynchronous exceptions are masked around both emissions and enabled
-- only while the action runs, as in 'Control.Exception.bracket'; an
-- exception that ends the action is rethrown unchanged after the end
-- event. One gap remains: an emission that blocks (a backend applying
-- back-pressure) can still be interrupted, and an end event interrupted
-- there is lost.
--
-- Downstream, begin and end are separate namespaces: a severity filter,
-- a frequency limiter or a backend selection can drop one without the
-- other.
module Hermod.Tracing.Span
  ( -- * Running an action in a span
    withSpan
  , withSpan_
  , withSpanNF
  , withSpanNF_
    -- * Where a span attaches
  , SpanTracer
  , rootSpans
  , currentSpan
    -- * Events
  , SpanTrace (..)
  , SpanContext (..)
  , SpanId (..)
  , SpanError (..)
  ) where

import           Hermod.Tracing.Trace (traceWith)
import           Hermod.Tracing.Types
import           Hermod.Tracing.Types.ShowT (showTHex)

import           Control.DeepSeq (NFData, force)
-- 'throwIO' has to be the one from base. UnliftIO's wraps an asynchronous
-- exception in @SyncExceptionWrapper@, which 'System.Timeout.timeout' and
-- @async@'s @cancel@ and @link@ no longer recognise as their own.
import           Control.Exception (AsyncException (..), Exception, SomeAsyncException (..),
                   SomeException (..), displayException, evaluate, fromException, mask,
                   throwIO, try)
import           Control.Monad (void)
import           Data.Aeson (Object, ToJSON (toJSON), Value (String), object, (.=))
import           Data.Bits (complement, rotateL, shiftL, shiftR, xor, (.&.), (.|.))
import           Data.IORef (IORef, atomicModifyIORef', newIORef)
import           Data.Text (Text, pack)
import qualified Data.Text as Text
import qualified Data.Text.Lazy as TL (toStrict)
import qualified Data.Text.Lazy.Builder as TB (toLazyText)
import qualified Data.Text.Lazy.Builder.RealFloat as TB (FPFormat (Fixed), formatRealFloat)
import           Data.Time.Clock.System (SystemTime (..), getSystemTime)
import           Data.Typeable (cast, typeOf)
import           Data.Word (Word64)
import           GHC.Clock (getMonotonicTimeNSec)
import           System.IO.Unsafe (unsafePerformIO)
import           UnliftIO (MonadUnliftIO, withRunInIO)

-- | Identifies a span. Unique within a process, and on one host also
--   across restarts of it: the high 24 bits are drawn once per process,
--   the low 40 bits count its spans. Two hosts can produce the same id,
--   so a consumer that merges hosts keys on the host as well.
newtype SpanId = SpanId { unSpanId :: Word64 }
  deriving (Eq, Ord, Show)

-- | Sixteen hexadecimal digits, the form of an OpenTelemetry span id. A
--   string and not a number: a 64-bit number does not survive consumers
--   that read JSON numbers as doubles.
instance ToJSON SpanId where
  toJSON :: SpanId -> Value
  toJSON = String . spanIdHex

spanIdHex :: SpanId -> Text
spanIdHex = Text.justifyRight 16 '0' . showTHex . unSpanId

-- | A span's place in its tree.
data SpanContext = SpanContext
  { scSpanId   :: !SpanId
    -- ^ The span itself.
  , scParentId :: !(Maybe SpanId)
    -- ^ The span it was opened in; 'Nothing' for a root.
  , scTraceId  :: !SpanId
    -- ^ The root of its tree, shared by every span of the tree. A
    --   root's own id.
  , scDepth    :: !Int
    -- ^ The number of its ancestors; 0 for a root.
  }
  deriving (Eq, Show)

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

-- | A span event. Every 'SpanBegin' pairs with exactly one end event,
--   which repeats its context and name and adds the duration in
--   milliseconds and, if the action ended with an exception, the error.
data SpanTrace
  = SpanBegin !SpanContext !Text
  | SpanEnd   !SpanContext !Text !Double !(Maybe SpanError)
  deriving (Show)

-- | A trace for span events, together with the span that the spans
--   opened on it become children of.
data SpanTracer m = SpanTracer !(Trace m SpanTrace) !(Maybe SpanContext)

-- | Every span opened on the result is a root: the start of a tree of
--   its own.
rootSpans :: Trace m SpanTrace -> SpanTracer m
rootSpans tr = SpanTracer tr Nothing

-- | The span that spans opened on this 'SpanTracer' become children of;
--   'Nothing' on 'rootSpans'. Inside 'withSpan' this is the action's own
--   span, for tagging other data with it.
currentSpan :: SpanTracer m -> Maybe SpanContext
currentSpan (SpanTracer _ ctx) = ctx

-- | Run an action inside a span. The action receives the 'SpanTracer' on
-- which to open child spans.
--
-- An exception that ends the action, synchronous or asynchronous, still
-- produces a 'SpanEnd' and is then rethrown unchanged.
--
-- The result is returned as the action produced it. Work that it left
-- unevaluated happens after the span, and is neither timed by it nor
-- attributed to it; see 'withSpanNF'.
{-# inlinable withSpan #-}
withSpan
  :: MonadUnliftIO m
  => SpanTracer m -> Text -> (SpanTracer m -> m a) -> m a
withSpan = withSpanCore noForce

-- | 'withSpan' for an action that opens no child spans.
{-# inlinable withSpan_ #-}
withSpan_
  :: MonadUnliftIO m
  => SpanTracer m -> Text -> m a -> m a
withSpan_ spans name action = withSpanCore noForce spans name (const action)

-- | 'withSpan', forcing the result to normal form inside the span. Lazy
-- IO and crash-on-force thunks are then timed by the span and attributed
-- to it. The cost is a full traversal of the result on every call.
{-# inlinable withSpanNF #-}
withSpanNF
  :: MonadUnliftIO m
  => NFData a
  => SpanTracer m -> Text -> (SpanTracer m -> m a) -> m a
withSpanNF = withSpanCore forceNF

-- | 'withSpanNF' for an action that opens no child spans.
{-# inlinable withSpanNF_ #-}
withSpanNF_
  :: MonadUnliftIO m
  => NFData a
  => SpanTracer m -> Text -> m a -> m a
withSpanNF_ spans name action = withSpanCore forceNF spans name (const action)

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
  -> SpanTracer m
  -> Text
  -> (SpanTracer m -> m a)
  -> m a
withSpanCore forceVal (SpanTracer tr parent) name action =
  withRunInIO $ \runInIO -> mask $ \restore -> do
    ctx <- newContext parent
    runInIO (traceWith tr (SpanBegin ctx name))
    !time_start <- getMonotonicTimeNSec
    result <- try @SomeException $ restore $ do
      a <- runInIO (action (SpanTracer tr (Just ctx)))
      forceVal a
      pure a
    !time_end <- getMonotonicTimeNSec
    let
      ms :: Double
      !ms = fromIntegral (time_end - time_start) / 1_000_000
      merr :: Maybe SpanError
      merr = either (Just . spanErrorFromException) (const Nothing) result
    runInIO (traceWith tr (SpanEnd ctx name ms merr))
    either throwIO pure result

newContext :: Maybe SpanContext -> IO SpanContext
newContext parent = do
  spanId <- newSpanId
  pure $! case parent of
    Nothing -> SpanContext
      { scSpanId   = spanId
      , scParentId = Nothing
      , scTraceId  = spanId
      , scDepth    = 0
      }
    Just p -> SpanContext
      { scSpanId   = spanId
      , scParentId = Just (scSpanId p)
      , scTraceId  = scTraceId p
      , scDepth    = scDepth p + 1
      }

-- The counter wraps after 2^40 spans. An id is then reused only against
-- a span opened that many spans earlier.
newSpanId :: IO SpanId
newSpanId = do
  n <- atomicModifyIORef' spanCounter (\c -> (c + 1, c))
  pure $! SpanId (processNonce .|. (n .&. counterMask))

counterMask :: Word64
counterMask = (1 `shiftL` 40) - 1

-- Starts at 1, so that no id is all zeros, which OpenTelemetry reserves
-- for "no span".
{-# NOINLINE spanCounter #-}
spanCounter :: IORef Word64
spanCounter = unsafePerformIO (newIORef 1)

-- The high 24 bits of every id of this process. Taken from the clocks
-- when the first span is opened: not random, but different from one
-- start of the process to the next, which is all it is for.
{-# NOINLINE processNonce #-}
processNonce :: Word64
processNonce = unsafePerformIO $ do
  MkSystemTime seconds nanoseconds <- getSystemTime
  monotonic <- getMonotonicTimeNSec
  let wall :: Word64
      wall = fromIntegral seconds * 1_000_000_000 + fromIntegral nanoseconds
  pure $! mix64 (wall `xor` (monotonic `rotateL` 32)) .&. complement counterMask

-- The finaliser of SplitMix64: every input bit affects every output bit,
-- so the high bits kept above vary with the low bits of the clocks.
mix64 :: Word64 -> Word64
mix64 z0 = z2 `xor` (z2 `shiftR` 31)
  where
  z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
  z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb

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
  forMachine _ (SpanBegin ctx name) = mconcat $
    "event" .= String "begin" : machineContext ctx name
  forMachine dtal (SpanEnd ctx name ms merr) = mconcat $
    "event" .= String "end" : machineContext ctx name ++ machineEnd dtal ms merr

  forHuman :: SpanTrace -> Text
  forHuman (SpanBegin ctx name) =
    humanContext "Span begin" ctx name
  forHuman (SpanEnd ctx name ms merr) =
    humanEnd ctx name ms merr

-- The fields both events share. A root has no @parent_span_id@ key.
machineContext :: SpanContext -> Text -> [Object]
machineContext ctx name =
  [ "span_id"  .= scSpanId ctx
  , "trace_id" .= scTraceId ctx
  , "depth"    .= scDepth ctx
  , "name"     .= name
  ] ++ maybe [] (\parent -> [ "parent_span_id" .= parent ]) (scParentId ctx)

-- The exception's text can be long and can quote the data that made the
-- action fail, so it is part of the error object only from 'DDetailed'
-- on; below that the object carries the exception's type alone.
machineEnd :: DetailLevel -> Double -> Maybe SpanError -> [Object]
machineEnd dtal ms merr =
  "duration_ms" .= ms : maybe [] (\err -> [ "error" .= errorValue err ]) merr
  where
  errorValue :: SpanError -> Value
  errorValue err
    | dtal >= DDetailed = toJSON err
    | otherwise         = object [ "exception" .= seException err ]

-- Indented by depth, so that the lines of one thread read as a tree.
humanContext :: Text -> SpanContext -> Text -> Text
humanContext label ctx name =
  Text.replicate (2 * scDepth ctx) " "
    <> label <> " [" <> spanIdHex (scSpanId ctx) <> "] " <> name

humanEnd :: SpanContext -> Text -> Double -> Maybe SpanError -> Text
humanEnd ctx name ms merr = let
  body :: Text
  body = humanContext "Span end  " ctx name
      <> " (" <> milliseconds ms <> " ms)"
  in maybe body (\err -> body <> " ERROR " <> seException err) merr

-- Three decimals, never in exponent notation: a resolution of a
-- microsecond.
milliseconds :: Double -> Text
milliseconds = TL.toStrict . TB.toLazyText . TB.formatRealFloat TB.Fixed (Just 3)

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
    "Start of a span: the operation name, a span_id shared with the matching end event, the trace_id shared by its whole tree, its depth in that tree and, unless it is a root, the parent_span_id of the span it was opened in."
  documentFor (Namespace _ ["Span", "End"]) = Just
    "End of a span. Repeats the fields of the start event and carries duration in ms and, if the span failed, an error object: the exception's type, and from detail level DDetailed on its message."
  documentFor _ =
    Nothing

  allNamespaces :: [Namespace SpanTrace]
  allNamespaces =
    [ Namespace [] ["Span", "Begin"]
    , Namespace [] ["Span", "End"]
    ]
