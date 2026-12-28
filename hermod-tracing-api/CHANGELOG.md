# Revision history for hermod-tracing-api

## NEXT

* `Trace`'s `(<>)` runs both sides one after the other in a single effect
  instead of `contra-tracer`'s arrow fan-out, and returns the other side
  unchanged if one side squelches. Same semantics (order of effects,
  squelching exactly when both sides do), much cheaper per message.
* New `:internal` module `Hermod.Tracing.Span`, re-exported from
  `Hermod.Tracing.API`: begin/end span tracing, with nesting. `withSpan`
  brackets an action and emits a `SpanBegin` and one `SpanEnd`; the end event
  carries the duration and, if the action ended with an exception, a
  `SpanError`.
  * Spans form trees. A span is opened on a `SpanTracer`: on `rootSpans tr`
    it is a root, and `withSpan` hands its action a `SpanTracer` on which
    spans become children of the one just opened. The context travels with
    that value only, never with the thread, so passing it to a forked thread
    is what makes the spans there children. `withSpan_` is `withSpan` for an
    action that opens no child spans; `currentSpan` gives the span an action
    runs in.
  * Every event carries a `SpanContext`: the span's id, its parent's id, the
    id of the root of its tree and its depth. The end event repeats it, so a
    tree can be rebuilt from end events alone. In the machine representation
    these are `span_id`, `parent_span_id` (absent for a root), `trace_id` and
    `depth`.
  * A `SpanId` is unique within a process and, on one host, across restarts:
    24 bits are drawn once per process, 40 bits count its spans. It is
    rendered as sixteen hexadecimal digits, a JSON string.
  * `withSpan` returns the result as the action produced it. `withSpanNF` /
    `withSpanNF_` force it to normal form inside the span, so that work left
    in a lazy result is timed by the span and attributed to it.
  * The pairing holds where the events are emitted: asynchronous exceptions
    are masked around both emissions, as in `bracket`. Downstream, begin and
    end are separate namespaces (`Span.Begin`, `Span.End`), so a severity
    filter, a frequency limiter or a backend selection can still drop one
    without the other.
  * An exception that ends the action is rethrown unchanged, so `timeout`,
    `cancel` and `link` keep working through a span.
  * `SpanError` names the exception's type, prefixed with `async:` for an
    asynchronous one (`async:ThreadKilled`). The exception's message is part
    of the machine representation from detail level `DDetailed` on.

## 1.1.0 -- October 2026

Everything a *library* needs to depend on `hermod-tracing-api` instead of
`contra-tracer`. All additions live in new modules; nothing new is reachable
through `Hermod.Tracing.Types` or `Hermod.Tracing.Trace`, so
`hermod-tracing-core-1.0.0` keeps building against this release. The one
behaviour change is in `Hermod.Tracing.API.contramapM` / `contramapMCond`,
whose effect no longer runs over a squelching trace (below).

* New `:internal` module `Hermod.Tracing.Trace.Construct`: `mkTrace`
  (build a trace from a callback; a terminal sink that drops control
  messages), `nullTrace` (named `mempty`), `natTrace` (change the monad with a
  natural transformation, control-preserving), `premapM` (Kleisli contramap in
  `contra-tracer` argument order, effect not run when squelched), the test
  helpers `debugTrace` / `stdoutTrace`, and the bridges `toContraTracer` /
  `fromContraTracer`.
* New `:internal` module `Hermod.Tracing.Types.ShowT`: `showT`, `showTHex`,
  `showTReal` (moved from `hermod-tracing-core`'s `Hermod.Tracing.Utils`,
  which re-exports them from 1.1.0 on), so instance-only packages no longer
  need `hermod-tracing-core`.
* `Hermod.Tracing.API` additionally exports `mkTrace`, `nullTrace`, `natTrace`,
  `premapM`, `debugTrace`, `stdoutTrace`, `Contravariant(..)`, `(>$<)`, `showT`,
  `showTHex`, `showTReal`, and documents the rules for using a `Trace` in a
  library (control direction, parameter rule, STM rule, never configure a
  merge).
* `Hermod.Tracing.API.contramapM` and `contramapMCond` are now built on the
  arrow representation, like `premapM`: the effect is run only when a
  downstream trace emits, so never over `nullTrace` / `mempty`; control
  messages pass through unchanged. Previously the effect always ran. Every
  Kleisli contramap in the public API (`contramapM`, `premapM`,
  `Hermod.Tracing.API.Tracer.contramapM`) now has these semantics and they
  differ only in argument order.
* New `:public` module `Hermod.Tracing.API.Trace`: the narrow plumbing subset
  of the front door (`Trace`, `traceWith`, `mkTrace`, `nullTrace`, `natTrace`,
  `Contravariant(..)`, `(>$<)`, `contramapM`, `premapM`, `contramapMCond`,
  `filterTrace`, `filterTraceMaybe`, `routingTrace`, `debugTrace`, `stdoutTrace`).
* New `:public` module `Hermod.Tracing.API.Tracer`: a `contra-tracer`-compatible
  vocabulary over `Trace` — `type Tracer = Trace`, `traceWith`, `mkTracer`,
  `nullTracer`, `natTracer`, `contramapM` (function-first argument order),
  `Contravariant(..)`, `(>$<)`, `debugTracer`, `stdoutTracer`. A library
  migrates by swapping `import Control.Tracer` for
  `import Hermod.Tracing.API.Tracer` and the build dependency for
  `hermod-tracing-api:public`. Do not import it unqualified together with
  `Hermod.Tracing.API`: `contramapM` is the same operation in both, defined
  with the opposite argument order.
* New `:public` module `Hermod.Tracing.API.ContraTracer`: `toContraTracer`,
  `fromContraTracer` for third-party APIs that still take a `contra-tracer`
  `Tracer`; kept separate so remaining bridges are greppable.
* `traceWith` is `INLINE`, as in `contra-tracer`. `premapM` (and so both
  `contramapM`s) is `INLINE` too, which lets GHC specialise the `Monad`
  dictionary away where the trace is built; `natTrace` is written so that its
  `INLINE` also fires for point-free uses such as `natTrace lift`.
* Haddock: removed the stale mention of `ForwarderAddr`.

## 1.0.0 -- July 2026

* Initial release.  Core types and combinators extracted from `trace-dispatcher`
  into this thin, low-dependency package so that libraries only need to depend
  on `hermod-tracing-api` to define tracers and call core combinators, without
  pulling in the full implementation stack.
* Modules under `Hermod.Tracing.Types.*` carry the stable type vocabulary:
  `Trace`, `LogFormatting`, `MetaTrace`, `Namespace`, `LoggingContext`,
  `SeverityS`, `SeverityF`, `Privacy`, `DetailLevel`, `Folding`, config types,
  and doc-collector types.
* `Hermod.Tracing.Trace` and `Hermod.Tracing.Trace.Combinators` expose the
  structural pipeline combinators: `traceWith`, `contramapM`, `contramapMCond`,
  `foldTraceM`, `foldCondTraceM`, `routingTrace`, `filterTrace`, `filterTraceMaybe`.
* `Hermod.Tracing.API` is the recommended single-import front door for packages
  that only need to define trace types and dispatch messages. Combinators in
  this module have ergonomic signatures: `contramapM`/`contramapMCond` take
  `(a -> m b)`, `filterTrace` takes `(a -> Bool)`, `foldTraceM`/`foldCondTraceM`
  take `(acc -> a -> m acc)` — `LoggingContext` and `TraceControl` are hidden
  from callers.
* Annotation and filtering combinators (`withNames`, `setSeverity`, `setDetails`,
  `withPrivacy`, `filterTraceBySeverity`, …) are not part of this package; they
  live in `hermod-tracing-core` as internal implementation details.
* `contramapM` and `contramapMCond` are pure (return `Trace m a`, not
  `m (Trace m a)`).
* `PrometheusM` constructor renamed to `LabelSetM` throughout
  `Hermod.Tracing.Types.Annotations`.
* `CounterM` field type changed from `Maybe Int` to `CounterAction` for
  clarity of intent (`CounterIncrement` / `CounterAdd`).
* `TraceOptionForwarder` JSON parsing no longer accepts the deprecated
  `connQueueSize` / `disconnQueueSize` fields. Use `queueSize` instead.
* Package split into two sublibraries: `hermod-tracing-api:internal` (types
  and combinators) and `hermod-tracing-api:public` (the `Hermod.Tracing.API`
  front door). Consumers depending on `hermod-tracing-api` and importing
  `Hermod.Tracing.API` are unaffected.
* Made `contramap` strict and removed `contramap'` and `>!$!<`.
* `TraceConfig`'s `tcResourceFrequency` and `tcLedgerMetricsFrequency` fields
  removed; replaced by `tcPeriodicTracers :: Map Text Word64`, a generalized
  map from an arbitrary periodic-tracer identifier to a cardinal number
  interpreted in an application-specific timeunit, potentially distinct per
  identifier.
* `TraceConfig`'s `tcNodeName` field renamed to `tcApplicationName`.
* Removed `ForwarderAddr` newtype. To specify forwarder connection, use
  `HowToConnect`.
