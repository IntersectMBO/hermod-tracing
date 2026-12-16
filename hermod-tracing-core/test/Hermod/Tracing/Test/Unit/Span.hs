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
  ) where

import           Hermod.Tracing
import           Hermod.Tracing.Span (SpanError (..), SpanTrace (..), withSpan, withSpanLazy)

import           Control.Concurrent (forkIO, killThread, threadDelay)
import           Control.Concurrent.Async (AsyncCancelled (..), async, cancel, link, waitCatch)
import           Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import           Control.Exception (AsyncException (ThreadKilled), MaskingState (..),
                   SomeException, fromException, getMaskingState, try)
import           Data.Aeson (Value (..))
import qualified Data.Aeson.KeyMap as KeyMap
import           Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import qualified Data.Text as Text
import           System.Timeout (timeout)

-- Tracer that captures raw SpanTrace values into an IORef.
captureTrace :: IORef [SpanTrace] -> Trace IO SpanTrace
captureTrace ref = Trace $ arrow $ emit $ \case
  (_, Right s) -> modifyIORef' ref (s :)
  (_, Left _)  -> pure ()

-- Fork @body@, wait until it signals that it is inside its span(s), kill
-- it, and return what it threw together with the recorded events. The
-- signal replaces a sleep: the kill can only arrive after the begin
-- events have been emitted.
runAndKill
  :: (Trace IO SpanTrace -> IO () -> IO ())
  -> IO (Either SomeException (), [SpanTrace])
runAndKill body = do
  ref       <- newIORef []
  insideMV  <- newEmptyMVar
  outcomeMV <- newEmptyMVar
  tid <- forkIO $
    try @SomeException (body (captureTrace ref) (putMVar insideMV ()))
      >>= putMVar outcomeMV
  takeMVar insideMV
  killThread tid
  outcome <- readMVar outcomeMV
  evs     <- reverse <$> readIORef ref
  pure (outcome, evs)

isThreadKilled :: SomeException -> Bool
isThreadKilled e = fromException e == Just ThreadKilled

testSpanHappy :: IO Bool
testSpanHappy = do
  ref <- newIORef []
  let tr = captureTrace ref
  _ <- withSpan tr "happy" $ do
    threadDelay 5_000
    pure (42 :: Int)
  evs <- reverse <$> readIORef ref
  pure $ case evs of
    [SpanBegin _ "happy", SpanEnd _ "happy" ms Nothing] -> ms > 0
    _ -> False

testSpanSyncException :: IO Bool
testSpanSyncException = do
  ref <- newIORef []
  let tr = captureTrace ref
  r <- try @SomeException $ withSpan tr "boom" (error "oops" :: IO Int)
  evs <- reverse <$> readIORef ref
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
  (outcome, evs) <- runAndKill $ \tr inside ->
    withSpan tr "longRunning" $ do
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
  (outcome, evs) <- runAndKill $ \tr inside ->
    withSpan tr "killed" $ do
      inside
      threadDelay 2_000_000
  pure $ case (outcome, evs) of
    ( Left e
      , [ SpanBegin _ "killed"
        , SpanEnd _ "killed" _ (Just (SpanError "async:ThreadKilled" _))
        ]
      ) -> isThreadKilled e
    _ -> False

testSpanNested :: IO Bool
testSpanNested = do
  ref <- newIORef []
  let tr = captureTrace ref
  _ <- withSpan tr "outer" $
         withSpan tr "inner" (pure (0 :: Int))
  evs <- reverse <$> readIORef ref
  pure $ case evs of
    [ SpanBegin outerA "outer"
      , SpanBegin innerA "inner"
      , SpanEnd   innerB "inner" _ Nothing
      , SpanEnd   outerB "outer" _ Nothing
      ] -> outerA == outerB && innerA == innerB && outerA /= innerA
    _ -> False

-- A kill unwinding through two spans: both end events are tagged as
-- asynchronous, and the original exception leaves the outer span.
testSpanNestedKill :: IO Bool
testSpanNestedKill = do
  (outcome, evs) <- runAndKill $ \tr inside ->
    withSpan tr "outer" $
      withSpan tr "inner" $ do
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
  ref <- newIORef []
  let tr = captureTrace ref
  r <- try @SomeException $
         timeout 50_000 $ withSpan tr "slow" (threadDelay 2_000_000)
  evs <- reverse <$> readIORef ref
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
  ref      <- newIORef []
  let tr   = captureTrace ref
  insideMV <- newEmptyMVar
  r <- try @SomeException $ do
    a <- async $ withSpan tr "linked" $ do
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
  evs <- reverse <$> readIORef ref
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
        (_, Right _) -> getMaskingState >>= \st -> modifyIORef' ref (st :)
        (_, Left _)  -> pure ()
  outside  <- getMaskingState
  inAction <- withSpan tr "returns" getMaskingState
  _ <- try @SomeException $ withSpan tr "throws" (error "oops" :: IO Int)
  _ <- timeout 20_000 $ withSpan tr "killed" (threadDelay 2_000_000)
  emitted <- readIORef ref
  pure $ inAction == outside
      && emitted == replicate 6 MaskedInterruptible

-- withSpan forces the result: a crash-on-force thunk is attributed to the span.
testSpanForceCatchesLazyCrash :: IO Bool
testSpanForceCatchesLazyCrash = do
  ref <- newIORef []
  let tr = captureTrace ref
  r <- try @SomeException $ withSpan tr "lazyCrash" $
         pure (error "deferred boom" :: Int)
  evs <- reverse <$> readIORef ref
  pure $ case (r, evs) of
    ( Left _
      , [ SpanBegin _ "lazyCrash"
        , SpanEnd _ "lazyCrash" _ (Just (SpanError "ErrorCall" _))
        ]
      ) -> True
    _ -> False

-- withSpanLazy skips the force; the span looks clean and the caller crashes.
testSpanLazyLetsCrashEscape :: IO Bool
testSpanLazyLetsCrashEscape = do
  ref <- newIORef []
  let tr = captureTrace ref
  thunk <- withSpanLazy tr "lazyEscape" $
             pure (error "deferred boom" :: Int)
  evs <- reverse <$> readIORef ref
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
  ref <- newIORef []
  let tr = captureTrace ref
  _ <- try @SomeException $ withSpan tr "boom" (error "oops" :: IO Int)
  evs <- readIORef ref
  pure $ case evs of
    (end@SpanEnd{} : _) ->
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
