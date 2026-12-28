{-# LANGUAGE LambdaCase          #-}
{-# LANGUAGE NumericUnderscores  #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications    #-}

module Hermod.Tracing.Test.Unit.Span
  ( testSpanHappy
  , testSpanSyncException
  , testSpanAsyncFromOtherThread
  , testSpanAsyncRethrowsOriginal
  , testSpanNested
  , testSpanNestedKill
  , testSpanTimeout
  , testSpanCancelLinked
  , testSpanMasking
  , testSpanForceCatchesLazyCrash
  , testSpanLazyLetsCrashEscape
  , testSpanErrorMessageByDetail
  , testSpanContext
  , testSpanChildInOtherThread
  , testSpanCurrentSpan
  , testSpanIds
  , testSpanRepresentation
  , testSpanThroughHermodTracer
  ) where

import           Hermod.Tracing
import           Hermod.Tracing.Test.Tracer (formattedMsgAsText, testTracer)
import           Hermod.Tracing.Types.TraceMessage (TraceMessage (..))

import           Control.Concurrent (forkIO, killThread, threadDelay)
import           Control.Concurrent.Async (AsyncCancelled (..), async, cancel, link, waitCatch)
import           Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import           Control.Exception (AsyncException (ThreadKilled), MaskingState (..),
                   SomeException, fromException, getMaskingState, try)
import           Control.Monad (void)
import           Data.Aeson (Value (..), decodeStrict, toJSON)
import qualified Data.Aeson.KeyMap as KeyMap
import           Data.Bits (shiftR)
import           Data.Char (isHexDigit)
import           Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import           Data.List (nub)
import qualified Data.Map.Strict as Map
import qualified Data.Text as Text
import           Data.Text.Encoding (encodeUtf8)
import           System.Timeout (timeout)

-- Tracer that captures raw SpanTrace values into an IORef.
captureTrace :: IORef [SpanTrace] -> Trace IO SpanTrace
captureTrace ref = Trace $ arrow $ emit $ \case
  (_, Right s) -> atomicModifyIORef' ref (\evs -> (s : evs, ()))
  (_, Left _)  -> pure ()

-- A 'SpanTracer' on which every span is a root, and the events it records.
captureSpans :: IO (SpanTracer IO, IO [SpanTrace])
captureSpans = do
  ref <- newIORef []
  pure (rootSpans (captureTrace ref), reverse <$> readIORef ref)

-- Fork @body@, wait until it signals that it is inside its span(s), kill
-- it, and return what it threw together with the recorded events. The
-- signal replaces a sleep: the kill can only arrive after the begin
-- events have been emitted.
runAndKill
  :: (SpanTracer IO -> IO () -> IO ())
  -> IO (Either SomeException (), [SpanTrace])
runAndKill body = do
  (spans, events) <- captureSpans
  insideMV  <- newEmptyMVar
  outcomeMV <- newEmptyMVar
  tid <- forkIO $
    try @SomeException (body spans (putMVar insideMV ()))
      >>= putMVar outcomeMV
  takeMVar insideMV
  killThread tid
  outcome <- readMVar outcomeMV
  evs     <- events
  pure (outcome, evs)

isThreadKilled :: SomeException -> Bool
isThreadKilled e = fromException e == Just ThreadKilled

testSpanHappy :: IO Bool
testSpanHappy = do
  (spans, events) <- captureSpans
  _ <- withSpan_ spans "happy" $ do
    threadDelay 5_000
    pure (42 :: Int)
  evs <- events
  pure $ case evs of
    [SpanBegin _ "happy", SpanEnd _ "happy" ms Nothing] -> ms > 0
    _ -> False

testSpanSyncException :: IO Bool
testSpanSyncException = do
  (spans, events) <- captureSpans
  r <- try @SomeException $ withSpan_ spans "boom" (error "oops" :: IO Int)
  evs <- events
  pure $ case (r, evs) of
    ( Left _
      , [ SpanBegin _ "boom"
        , SpanEnd _ "boom" _ (Just (SpanError "ErrorCall" _))
        ]
      ) -> True
    _ -> False

-- Sibling thread kills the span-running thread. Expect SpanBegin +
-- SpanEnd with an "async:" exception tag, and the exception rethrown.
testSpanAsyncFromOtherThread :: IO Bool
testSpanAsyncFromOtherThread = do
  (outcome, evs) <- runAndKill $ \spans inside ->
    withSpan_ spans "longRunning" $ do
      inside
      threadDelay 2_000_000
  pure $ case (outcome, evs) of
    ( Left _
      , [ SpanBegin _ "longRunning"
        , SpanEnd _ "longRunning" _ (Just (SpanError tag _))
        ]
      ) -> "async:" `Text.isPrefixOf` tag
    _ -> False

-- The exception that leaves a killed span is the one that was thrown at
-- it, still asynchronous: not a synchronous wrapper around it. The end
-- event names the constructor.
testSpanAsyncRethrowsOriginal :: IO Bool
testSpanAsyncRethrowsOriginal = do
  (outcome, evs) <- runAndKill $ \spans inside ->
    withSpan_ spans "killed" $ do
      inside
      threadDelay 2_000_000
  pure $ case (outcome, evs) of
    ( Left e
      , [ SpanBegin _ "killed"
        , SpanEnd _ "killed" _ (Just (SpanError "async:ThreadKilled" _))
        ]
      ) -> isThreadKilled e
    _ -> False

-- The events of an inner span lie between those of the outer one, and
-- each end event repeats the context of its begin event.
testSpanNested :: IO Bool
testSpanNested = do
  (spans, events) <- captureSpans
  _ <- withSpan spans "outer" $ \inOuter ->
         withSpan_ inOuter "inner" (pure (0 :: Int))
  evs <- events
  pure $ case evs of
    [ SpanBegin outerA "outer"
      , SpanBegin innerA "inner"
      , SpanEnd   innerB "inner" _ Nothing
      , SpanEnd   outerB "outer" _ Nothing
      ] -> outerA == outerB && innerA == innerB
           && scSpanId outerA /= scSpanId innerA
    _ -> False

-- A kill unwinding through two spans: both end events are tagged as
-- asynchronous, and the original exception leaves the outer span.
testSpanNestedKill :: IO Bool
testSpanNestedKill = do
  (outcome, evs) <- runAndKill $ \spans inside ->
    withSpan spans "outer" $ \inOuter ->
      withSpan_ inOuter "inner" $ do
        inside
        threadDelay 2_000_000
  pure $ case (outcome, evs) of
    ( Left e
      , [ SpanBegin _ "outer"
        , SpanBegin _ "inner"
        , SpanEnd _ "inner" _ (Just (SpanError tagInner _))
        , SpanEnd _ "outer" _ (Just (SpanError tagOuter _))
        ]
      ) -> isThreadKilled e
           && "async:" `Text.isPrefixOf` tagInner
           && "async:" `Text.isPrefixOf` tagOuter
    _ -> False

-- 'timeout' recognises its own exception only if the span rethrows it
-- unchanged; then it returns 'Nothing' instead of throwing.
testSpanTimeout :: IO Bool
testSpanTimeout = do
  (spans, events) <- captureSpans
  r <- try @SomeException $
         timeout 50_000 $ withSpan_ spans "slow" (threadDelay 2_000_000)
  evs <- events
  pure $ case (r, evs) of
    ( Right Nothing
      , [ SpanBegin _ "slow"
        , SpanEnd _ "slow" _ (Just (SpanError tag _))
        ]
      ) -> "async:" `Text.isPrefixOf` tag
    _ -> False

-- Cancelling a linked 'async' that runs a span: 'link' ignores a thread
-- that ends with 'AsyncCancelled', so the linking thread (this one) must
-- not receive 'ExceptionInLinkedThread'.
testSpanCancelLinked :: IO Bool
testSpanCancelLinked = do
  (spans, events) <- captureSpans
  insideMV <- newEmptyMVar
  r <- try @SomeException $ do
    a <- async $ withSpan_ spans "linked" $ do
      putMVar insideMV ()
      threadDelay 2_000_000
    link a
    takeMVar insideMV
    cancel a
    res <- waitCatch a
    -- The link thread throws asynchronously, if it throws at all; this
    -- wait only gives a wrongly thrown exception the time to arrive.
    threadDelay 50_000
    pure res
  evs <- events
  pure $ case (r, evs) of
    ( Right (Left e)
      , [ SpanBegin _ "linked"
        , SpanEnd _ "linked" _ (Just (SpanError "async:AsyncCancelled" _))
        ]
      ) -> fromException e == Just AsyncCancelled
    _ -> False

-- Both events are emitted with asynchronous exceptions masked, on every
-- exit path, so that none can separate a begin from its end. The mask is
-- the interruptible one: an emission that blocks must stay killable. The
-- action itself runs in the caller's masking state.
testSpanMasking :: IO Bool
testSpanMasking = do
  ref <- newIORef []
  let tr :: Trace IO SpanTrace
      tr = Trace $ arrow $ emit $ \case
        (_, Right _) -> getMaskingState >>= \st ->
                          atomicModifyIORef' ref (\sts -> (st : sts, ()))
        (_, Left _)  -> pure ()
      spans = rootSpans tr
  outside  <- getMaskingState
  inAction <- withSpan_ spans "returns" getMaskingState
  _ <- try @SomeException $ withSpan_ spans "throws" (error "oops" :: IO Int)
  _ <- timeout 20_000 $ withSpan_ spans "killed" (threadDelay 2_000_000)
  emitted <- readIORef ref
  pure $ inAction == outside
      && emitted == replicate 6 MaskedInterruptible

-- withSpanNF forces the result: a crash-on-force thunk is attributed to the span.
testSpanForceCatchesLazyCrash :: IO Bool
testSpanForceCatchesLazyCrash = do
  (spans, events) <- captureSpans
  r <- try @SomeException $ withSpanNF_ spans "lazyCrash" $
         pure (error "deferred boom" :: Int)
  evs <- events
  pure $ case (r, evs) of
    ( Left _
      , [ SpanBegin _ "lazyCrash"
        , SpanEnd _ "lazyCrash" _ (Just (SpanError "ErrorCall" _))
        ]
      ) -> True
    _ -> False

-- withSpan does not force; the span looks clean and the caller crashes.
testSpanLazyLetsCrashEscape :: IO Bool
testSpanLazyLetsCrashEscape = do
  (spans, events) <- captureSpans
  thunk <- withSpan_ spans "lazyEscape" $
             pure (error "deferred boom" :: Int)
  evs <- events
  crashed <- try @SomeException (pure $! thunk)
  pure $ case (crashed, evs) of
    ( Left _
      , [ SpanBegin _ "lazyEscape"
        , SpanEnd _ "lazyEscape" _ Nothing
        ]
      ) -> True
    _ -> False

-- The exception's text is part of the machine representation only from
-- 'DDetailed' on; below that the error object carries the type alone.
testSpanErrorMessageByDetail :: IO Bool
testSpanErrorMessageByDetail = do
  (spans, events) <- captureSpans
  _ <- try @SomeException $ withSpan_ spans "boom" (error "oops" :: IO Int)
  evs <- events
  pure $ case evs of
    [_, end@SpanEnd{}] ->
      let errorAt dtl = case KeyMap.lookup "error" (forMachine dtl end) of
            Just (Object o) -> Just o
            _               -> Nothing
          messageAt dtl = errorAt dtl >>= KeyMap.lookup "message"
          typeAt dtl    = errorAt dtl >>= KeyMap.lookup "exception"
      in     typeAt DNormal == Just (String "ErrorCall")
          && messageAt DMinimal == Nothing
          && messageAt DNormal  == Nothing
          && case messageAt DDetailed of
               Just (String msg) -> "oops" `Text.isPrefixOf` msg
               _                 -> False
          && messageAt DMaximum == messageAt DDetailed
    _ -> False

-- A span is a child of the span whose 'SpanTracer' it was opened on, and
-- of nothing else: "detached" runs inside "outer" but is opened on the
-- root tracer, so it starts a tree of its own.
testSpanContext :: IO Bool
testSpanContext = do
  (spans, events) <- captureSpans
  withSpan spans "outer" $ \inOuter -> do
    withSpan_ inOuter "first" (pure ())
    withSpan inOuter "second" $ \inSecond ->
      withSpan_ inSecond "leaf" (pure ())
    withSpan_ spans "detached" (pure ())
  evs <- events
  let begins = [ (name, ctx) | SpanBegin ctx name <- evs ]
      ends   = [ (name, ctx) | SpanEnd ctx name _ _ <- evs ]
      order  = flip map evs $ \case
        SpanBegin _ name -> "+" <> name
        SpanEnd _ name _ _ -> "-" <> name
  pure $ case traverse (`lookup` begins) ["outer", "first", "second", "leaf", "detached"] of
    Just [outer, first, second, leaf, detached] ->
         order == [ "+outer", "+first", "-first", "+second", "+leaf", "-leaf"
                  , "-second", "+detached", "-detached", "-outer" ]
      && all (\(name, ctx) -> lookup name ends == Just ctx) begins
      -- a root: no parent, its own trace
      && scParentId outer == Nothing
      && scTraceId outer == scSpanId outer
      && scDepth outer == 0
      -- siblings share the parent
      && scParentId first == Just (scSpanId outer)
      && scParentId second == Just (scSpanId outer)
      && map scDepth [first, second] == [1, 1]
      -- a grandchild hangs off its parent, in the root's trace
      && scParentId leaf == Just (scSpanId second)
      && scDepth leaf == 2
      && all ((== scSpanId outer) . scTraceId) [first, second, leaf]
      && scParentId detached == Nothing
      && scTraceId detached == scSpanId detached
    _ -> False

-- The context travels with the 'SpanTracer' into another thread. The
-- child there keeps running after the parent's action has returned, so
-- the parent's end event comes first.
testSpanChildInOtherThread :: IO Bool
testSpanChildInOtherThread = do
  (spans, events) <- captureSpans
  childBegun <- newEmptyMVar
  release    <- newEmptyMVar
  childDone  <- newEmptyMVar
  withSpan spans "parent" $ \inParent -> do
    void $ forkIO $ do
      withSpan_ inParent "child" $ do
        putMVar childBegun ()
        takeMVar release
      putMVar childDone ()
    takeMVar childBegun
  putMVar release ()
  takeMVar childDone
  evs <- events
  pure $ case evs of
    [ SpanBegin parent "parent"
      , SpanBegin child "child"
      , SpanEnd _ "parent" _ Nothing
      , SpanEnd child' "child" _ Nothing
      ] -> scParentId child == Just (scSpanId parent)
           && scTraceId child == scSpanId parent
           && scDepth child == 1
           && child' == child
    _ -> False

-- 'currentSpan' is the span the action runs in: the context its events
-- carry. The root tracer has none.
testSpanCurrentSpan :: IO Bool
testSpanCurrentSpan = do
  (spans, events) <- captureSpans
  seen <- withSpan spans "outer" $ \inOuter ->
    withSpan inOuter "inner" $ \inInner ->
      pure (currentSpan inOuter, currentSpan inInner)
  evs <- events
  pure $ case (currentSpan spans, seen, evs) of
    ( Nothing
      , (Just outer, Just inner)
      , [SpanBegin outer' "outer", SpanBegin inner' "inner", _, _]
      ) -> outer == outer' && inner == inner'
    _ -> False

-- Ids differ from span to span, share the 24 bits drawn for the process,
-- and are rendered as sixteen hexadecimal digits.
testSpanIds :: IO Bool
testSpanIds = do
  (spans, events) <- captureSpans
  mapM_ (\name -> withSpan_ spans name (pure ())) ["a", "b", "c"]
  evs <- events
  let ids = [ scSpanId ctx | SpanBegin ctx _ <- evs ]
      processBits (SpanId w) = w `shiftR` 40
      isHex16 = \case
        String t -> Text.length t == 16 && Text.all isHexDigit t
        _        -> False
  pure $ length ids == 3
      && length (nub ids) == 3
      && length (nub (map processBits ids)) == 1
      && all (isHex16 . toJSON) ids

-- What a consumer sees: ids as strings, @parent_span_id@ only on a child, and
-- the end event repeating the begin event's fields. The human form is
-- indented by depth and gives the duration without an exponent.
testSpanRepresentation :: IO Bool
testSpanRepresentation = do
  (spans, events) <- captureSpans
  withSpan spans "outer" $ \inOuter ->
    withSpan_ inOuter "inner" (pure ())
  evs <- events
  pure $ case evs of
    [ outerBegin@(SpanBegin outer _)
      , innerBegin@(SpanBegin inner _)
      , innerEnd
      , outerEnd
      ] ->
      let field ev key = KeyMap.lookup key (forMachine DNormal ev)
          contextKeys  = ["span_id", "trace_id", "depth", "name"]
          rootId       = toJSON (scSpanId outer)
      in     field outerBegin "event" == Just (String "begin")
          && field outerBegin "span_id" == Just rootId
          && field outerBegin "trace_id" == Just rootId
          && field outerBegin "depth" == Just (Number 0)
          && field outerBegin "name" == Just (String "outer")
          && field outerBegin "parent_span_id" == Nothing
          && field innerBegin "span_id" == Just (toJSON (scSpanId inner))
          && field innerBegin "parent_span_id" == Just rootId
          && field innerBegin "trace_id" == Just rootId
          && field innerBegin "depth" == Just (Number 1)
          && field innerEnd "event" == Just (String "end")
          && all (\key -> field innerEnd key == field innerBegin key)
                 ("parent_span_id" : contextKeys)
          && all (\key -> field outerEnd key == field outerBegin key)
                 ("parent_span_id" : contextKeys)
          && (case field innerEnd "duration_ms" of
                Just (Number _) -> True
                _               -> False)
          && "Span begin [" `Text.isPrefixOf` forHuman outerBegin
          && "  Span begin [" `Text.isPrefixOf` forHuman innerBegin
          && "  Span end   [" `Text.isPrefixOf` forHuman innerEnd
          && not (Text.any (== 'e') (Text.takeWhileEnd (/= '(') (forHuman innerEnd)))
    _ -> False

-- The whole pipeline: a configured hermod tracer, machine format. The
-- events arrive under the tracer's prefix in the @Span.Begin@ and
-- @Span.End@ namespaces, with the parent link in the payload.
testSpanThroughHermodTracer :: IO Bool
testSpanThroughHermodTracer = do
  ref     <- newIORef []
  backend <- testTracer ref
  tr      <- mkHermodTracer backend mempty Nothing ["Node"]
  confState <- emptyConfigReflection
  configureTracers confState config [tr]
  withSpan (rootSpans tr) "outer" $ \inOuter ->
    withSpan_ inOuter "inner" (pure ())
  msgs <- reverse <$> readIORef ref
  let decoded :: Maybe [TraceMessage]
      decoded = traverse (decodeStrict . encodeUtf8 . formattedMsgAsText) msgs
  pure $ case decoded of
    Just tms@[outerBegin, innerBegin, innerEnd, outerEnd] ->
      let field tm key = KeyMap.lookup key (tmsgData tm)
      in     map tmsgNS tms == [ "Node.Span.Begin", "Node.Span.Begin"
                               , "Node.Span.End", "Node.Span.End" ]
          && all ((== Info) . tmsgSev) tms
          && map (`field` "name") tms
               == map (Just . String) ["outer", "inner", "inner", "outer"]
          && field outerBegin "parent_span_id" == Nothing
          && field innerBegin "parent_span_id" == field outerBegin "span_id"
          && field innerEnd "parent_span_id" == field outerEnd "span_id"
          && all (\tm -> field tm "trace_id" == field outerBegin "span_id") tms
    _ -> False
  where
  config :: TraceConfig
  config = emptyTraceConfig
    { tcOptions = Map.fromList
        [ ( []
          , [ ConfSeverity (SeverityF (Just Info))
            , ConfDetail DNormal
            , ConfBackend [Stdout MachineFormat]
            ]
          )
        ]
    }
