{-# LANGUAGE ScopedTypeVariables #-}
{-# OPTIONS_GHC -Wno-unused-imports  #-}

import           Prelude hiding (readFile, writeFile)

import           Data.Aeson
import qualified Data.ByteString.Char8 as BS
import           Data.Text (Text, breakOn, replace, stripEnd)
import           Data.Text.Encoding
import           Data.Text.IO (readFile)
import           System.Environment (lookupEnv)
import           Test.Tasty
import           Test.Tasty.HUnit
import           Test.Tasty.QuickCheck

import           Hermod.Tracing
import           Hermod.Tracing.Test.Oracles
import           Hermod.Tracing.Test.Script
import           Hermod.Tracing.Test.Tracer
import           Hermod.Tracing.Test.Unit.Aggregation
import           Hermod.Tracing.Test.Unit.ConfigFile
import           Hermod.Tracing.Test.Unit.Configuration
import           Hermod.Tracing.Test.Unit.DataPoint
import           Hermod.Tracing.Test.Unit.Documentation
import           Hermod.Tracing.Test.Unit.EKG
import           Hermod.Tracing.Test.Unit.FrequencyLimiting
import           Hermod.Tracing.Test.Unit.Hostname
import           Hermod.Tracing.Test.Unit.Reconfiguration
import           Hermod.Tracing.Test.Unit.Routing
import           Hermod.Tracing.Test.Unit.Span
import           Hermod.Tracing.Test.Unit.StdoutTracer
import           Hermod.Tracing.Test.Unit.Trivial


main :: IO ()
main = lookupEnv hostnameChildVar >>= maybe (defaultMain tests) (const hostnameChild)

-- Add unitTests to the main test group
tests :: TestTree
tests = testGroup "Tests"
  [ unitTests
  , hostnameTests
  , localTests
  ]

unitTests :: TestTree
unitTests = testGroup "hermod-tracing-core-unit-tests"
    [
        testCase "testTrivial1" $ do
        res <- test1
        bres <- testLoggingMessagesEq res test1Res
        assertBool "testTrivial1" bres
    , testCase "testTrivial2" $ do
        res <- test2
        bres <- testLoggingMessagesEq res test2Res
        assertBool "testTrivial2" bres
    , testCase "testAggregation" $ do
        res <- testAggregation
        bres <- testLoggingMessagesEq res testAggResult
        assertBool "testAggregation" bres
    , testCase "testRouting" $ do
        res <- testRouting
        bres <- testLoggingMessagesEq res testRoutingResult
        assertBool "testRouting" bres
    , testCase "testConfig" $ do
        res <- testConfig
        bres <- testLoggingMessagesEq res testConfigResult
        assertBool "testConfig" bres
    , testCase "testReconfigurationLiveHeap" testReconfigurationLiveHeap
    , testCase "testConfigFileParsing" $ do
        res <- testConfigFileParsing
        assertEqual "testConfigFileParsing"
            (show testConfigFileParsingResult)
            (show res)
    , testCase "testNestedLegacyConfigParsing" $ do
        res <- testNestedLegacyConfigParsing
        assertEqual "testNestedLegacyConfigParsing"
            (show testLegacyConfigParsingResult)
            (show res)
    , testCase "testTopLevelLegacyConfigParsing" $
        assertParseFailure testTopLevelLegacyConfigParsing
    , testCase "testNegativeFrequencyParsing" $
        assertParseFailure testNegativeFrequencyParsing
    , testCase "testLegacyConfigFileParsing" $ do
        res <- testLegacyConfigFileParsing
        assertEqual "testLegacyConfigFileParsing"
            (show testLegacyConfigFileParsingResult)
            (show res)
    , testCase "testReferencedLegacyFileDirectly" $
        assertParseFailure testReferencedLegacyFileDirectly
    , testCase "testBothLayoutsParsing" $ do
        res <- testBothLayoutsParsing
        assertEqual "testBothLayoutsParsing"
            (Just "current", [ConfSeverity (SeverityF (Just Info))])
            res
    , testCase "testNestedBothLayoutsParsing" $ do
        res <- testNestedBothLayoutsParsing
        assertEqual "testNestedBothLayoutsParsing"
            (Just "current", [ConfSeverity (SeverityF (Just Info))])
            res
    , testCase "testTopLevelCurrentNestedLegacyParsing" $ do
        res <- testTopLevelCurrentNestedLegacyParsing
        assertEqual "testTopLevelCurrentNestedLegacyParsing"
            (Just "current", [ConfSeverity (SeverityF (Just Info))])
            res
    , testCase "testDocGeneration" $ do
        actual <- docTracers
        expected <- readFile "test/data/docGeneration.md"
        let actual' = fst $ breakOn "Configuration:" actual
        assertEqual "testDocGeneration"
            (stripEnd expected)
            (stripEnd actual')
    , testCase "testEKG" $ do
        res <- testEKG
        assertBool "testEKG" (res == 1000)
    , testCase "testDatapoint" $ do
        res <- testDataPoint
        assertBool "testDatapoint" (show res == testDataPointResult)
    , testCase "testLimiting" $ do
        _res <- testLimiting
        assertBool "testLimiting" True -- currently not verified
    , testCase "testSpanHappy" $ do
        ok <- testSpanHappy
        assertBool "testSpanHappy" ok
    , testCase "testSpanSyncException" $ do
        ok <- testSpanSyncException
        assertBool "testSpanSyncException" ok
    , testCase "testSpanAsyncFromOtherThread" $ do
        ok <- testSpanAsyncFromOtherThread
        assertBool "testSpanAsyncFromOtherThread" ok
    , testCase "testSpanAsyncRethrowsOriginal" $ do
        ok <- testSpanAsyncRethrowsOriginal
        assertBool "testSpanAsyncRethrowsOriginal" ok
    , testCase "testSpanNested" $ do
        ok <- testSpanNested
        assertBool "testSpanNested" ok
    , testCase "testSpanNestedKill" $ do
        ok <- testSpanNestedKill
        assertBool "testSpanNestedKill" ok
    , testCase "testSpanTimeout" $ do
        ok <- testSpanTimeout
        assertBool "testSpanTimeout" ok
    , testCase "testSpanCancelLinked" $ do
        ok <- testSpanCancelLinked
        assertBool "testSpanCancelLinked" ok
    , testCase "testSpanMasking" $ do
        ok <- testSpanMasking
        assertBool "testSpanMasking" ok
    , testCase "testSpanForceCatchesLazyCrash" $ do
        ok <- testSpanForceCatchesLazyCrash
        assertBool "testSpanForceCatchesLazyCrash" ok
    , testCase "testSpanLazyLetsCrashEscape" $ do
        ok <- testSpanLazyLetsCrashEscape
        assertBool "testSpanLazyLetsCrashEscape" ok
    , testCase "testSpanErrorMessageByDetail" $ do
        ok <- testSpanErrorMessageByDetail
        assertBool "testSpanErrorMessageByDetail" ok
    , testCase "testSpanContext" $ do
        ok <- testSpanContext
        assertBool "testSpanContext" ok
    , testCase "testSpanChildInOtherThread" $ do
        ok <- testSpanChildInOtherThread
        assertBool "testSpanChildInOtherThread" ok
    , testCase "testSpanCurrentSpan" $ do
        ok <- testSpanCurrentSpan
        assertBool "testSpanCurrentSpan" ok
    , testCase "testSpanIds" $ do
        ok <- testSpanIds
        assertBool "testSpanIds" ok
    , testCase "testSpanRepresentation" $ do
        ok <- testSpanRepresentation
        assertBool "testSpanRepresentation" ok
    , testCase "testSpanThroughHermodTracer" $ do
        ok <- testSpanThroughHermodTracer
        assertBool "testSpanThroughHermodTracer" ok
    , testCase "testStdoutTracerHiraganaSurvives" $ do
        ok <- testStdoutTracerHiraganaSurvives
        assertBool "testStdoutTracerHiraganaSurvives" ok
    ]

localTests :: TestTree
localTests = localOption (QuickCheckTests 10) $ testGroup "hermod-tracing-core"
    [ testProperty "single-threaded send tests" $
        runScriptSimple 1.0 oracleMessages
    , testProperty "multi-threaded send tests" $
        runScriptMultithreaded 1.0 oracleMessages
    --  , testProperty "multi-threaded send tests with reconfiguration" $
    --      runScriptMultithreadedWithReconfig 1.0 oracleMessages
    , testProperty "reconfiguration stress test" $
        runScriptMultithreadedWithConstantReconfig 1.0 (\ _ _ -> property True)
    ]
