# Gaps: base (async, event, lifecycle and friends)

Status: type-checked only, never run.

## Dropped by scope decision

observableInternal/, observable.ts, stream.ts, paging.ts, performance.ts, decorators, telemetry parts of errors.ts and actions.ts.
`Event.fromObservable` goes with them: its callers (languageService, quickInputList, quickTree) use an `Emitter` or `Value_With_Change_Event`.

## Skipped: no caller among the files of docs/monaco-files.tsv

- async.ts: rejectIfNotCanceled, notCancellablePromise, raceCancellablePromises, raceTimeout, asPromise, promiseWithResolvers, SharedExclusiveSequencer, ThrottlerByKey, SequencerByKey, Barrier, AutoOpenBarrier, disposableLongTimeout, sequence, firstParallel, Limiter, Queue, LimitedQueue, ResourceQueue, TaskQueue, ProcessTimeRunOnceScheduler, RunOnceWorker, ThrottledWorker, installFakeRunWhenIdle, retry, TaskSequentializer, IntervalCounter, Promises, StatefulPromise, LazyStatefulPromise, AsyncIterableObject, AsyncIterableSource, cancellableIterable, AsyncReader, createTimeout, MicrotaskDelay.
- event.ts: Event.split, buffer, forward, toPromise, accumulate, throttle, defer, onceIf, forEach; Relay, AsyncEmitter, DynamicListEventMultiplexer, trackSetChanges, EventProfiling, the leak monitor.
- errors.ts: SerializedError and transformErrorForSerialization (only used by the dropped worker protocol).
- cancellation.ts: token pool, abort signals, cancelOnDispose.
- history.ts: HistoryNavigator2.

## Ported as something else

- Promise, DeferredPromise, CancelablePromise: `Promise(T)`, reference counted, with callbacks instead of await.
- webWorker.ts and its RPC protocol: thread-pool jobs (`job_run`, `promise_from_job`). There is no message channel; jobs share memory.
- buffer.ts: `VSBuffer` is `[]u8`; integers `core:encoding/endian`, hex `core:encoding/hex`, base64 `core:encoding/base64`, indexOf `core:bytes`.
- assert, ok, assertFn: Odin's `assert`. assertNever: `unreachable()`.
- Event.chain: nested `event_map` / `event_filter` / ... calls.
- push and unshift of LinkedList return the node; `linked_list_remove` replaces the returned remove function.
- coalesce for async iterables: `async_iterable_producer_filter`.
- isThenable, isCancellationToken, isDisposable: JavaScript type tests, not needed.

## Different behaviour

- `Emitter` (core.odin) delivers an event fired by a listener at once, nested. Upstream first finishes the running event. `Hook_Emitter` keeps upstream's order.
- `Disposable_Store` (core.odin) does not remove duplicates: adding the same disposable twice runs it twice, unless it comes from `to_disposable`.
- No leak tracking (setDisposableTracker, markAsSingleton, leak warnings).
- `Mutable_Disposable` and `Disposable_Map` dispose a value set after their own destruction; upstream leaks it.
- `Microtask_Emitter` delivers events that listeners fire during a flush; upstream loses them.
- A cancelled job that has started keeps its thread until its `work` polls `job_is_cancelled` or returns.
- Idle callbacks run at the end of a loop turn with a 15 ms budget. The loop does not know about pending input of the host.
- Messages are English only (no nls).
