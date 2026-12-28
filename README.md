# my-tca-linter

A collection of lint rules for [The Composable Architecture (TCA)](https://github.com/pointfreeco/swift-composable-architecture), built on [swift-ast-lint](https://github.com/Ryu0118/swift-ast-lint).

## Installation

```bash
curl -fsSL https://raw.githubusercontent.com/Ryu0118/my-tca-linter/main/install.sh | bash
```

### Nest ([mtj0928/nest](https://github.com/mtj0928/nest))

```bash
nest install Ryu0118/my-tca-linter
```

### Mise ([jdx/mise](https://github.com/jdx/mise))

```bash
mise use -g github:Ryu0118/my-tca-linter
```

### Build from source

Requires Swift 6.2+ on macOS 15+ or supported Linux distributions.

```bash
git clone https://github.com/Ryu0118/my-tca-linter.git
cd my-tca-linter
swift build -c release
```

## Dependency injection audit (opt-in)

Check whether each test case explicitly injects the dependency endpoints that its reducer actions
access. Analyze the **current** production and test sources together; no Git baseline is needed.

```bash
my-tca-linter dependency-audit \
  --source Sources/PortalFeature \
  --test Tests/PortalFeatureTests
```

Both flags are repeatable and accept a Swift file or directory. Directory inputs recursively include
Swift files, skipping hidden files and symbolic links. Supply the relevant production and test
modules together, including parent reducer tests when applicable.

For each recognizable TestStore action, the audit reports a warning at the test's send or receive
location when it finds a direct dependency access without a matching explicit override. The warning
includes the test function, action and endpoint. Existing accesses are checked, not just newly changed
ones. The summary distinguishes checked endpoint/action pairs, explicitly injected pairs, missing
overrides, and inconclusive evidence. It also counts recognized test functions scanned, with and
without identifiable TestStore actions. Tests without action evidence are not failures.
Use `--format json` for structured findings and counts with
stable JSON keys. Findings are advisory by default (exit 0). To gate the audit on missing explicit
overrides, pass `--fail-on-missing`: a missing override exits 1, while unknown findings alone never
fail. Invalid arguments, unreadable inputs, or invalid Swift syntax return 2.

- Recognizes key-path and type-based `@Dependency` bindings, direct endpoint calls, direct callable
  values such as `uuid()`, and scalar/property access such as `date.now`. Matches only the action
  being exercised, not every declared dependency in a reducer.
- Resolves unambiguous reducer extensions and simple helper call paths in the supplied sources.
  Conditional, indirect, or otherwise unsupported execution paths are inconclusive rather than
  definite missing injections.
- Recognizes local TestStore constructors, simple same-file fixture factories, explicit
  `withDependencies` scopes and assignments to `store.dependencies` before a directly observed
  send or receive. Each test/store has its own override evidence; overriding one endpoint does not
  cover a different endpoint. A whole-client factory, unrecognized setup, or dependency trait can
  leave the effective endpoint unknown.
- Cannot type-check dynamic dependency resolution, defaults, overloads, protocol dispatch, arbitrary
  test helper chains, child reducer effects, payload-dependent flow or asynchronous execution order.
  Some member calls are convenience methods backed by a differently named injectable endpoint.
  A warning is a candidate for review, not proof that a runtime test must fail. An inconclusive or
  empty result is not proof that all dependencies are injected. Continue to run affected tests with
  strict unimplemented test values.

This command is explicit rather than a normal per-file lint rule because the result depends on
multiple source and test files. It avoids the per-file cache so changing a fixture or reducer cannot
reuse stale cross-file evidence. Ordinary lint invocations and their YAML configuration are unchanged.

## Use case test isolation audit (opt-in)

Use this cross-file audit in addition to TestStore endpoint-injection analysis when testing
dependency-backed use cases:

```bash
my-tca-linter usecase-test-isolation-audit \
  --source Sources/ExampleUseCase \
  --source Sources/ExampleUseCaseLive \
  --test Tests/ExampleUseCaseLiveTests
```

A `static let liveValue = .live()` can keep a single actor alive for the process. If that actor
has stored `@Dependency` properties, its identity, mutable state, and captured initial dependency
fallback can be reused between tests. Current dependency overrides may still take precedence;
a singleton is a risk, not proof that a particular test must fail.

The audit only reports a direct, unqualified `SomeUseCase.liveValue` reference in supplied test
sources when it has positive evidence in supplied production sources: one unambiguous file-scope
`@DependencyClient struct SomeUseCase`, a `DependencyKey` extension containing the static
`let liveValue` initialized by a zero-argument `.live()` / `Self.live()`, and a factory returning
`Self` with a closure capturing a locally constructed nested actor with stored `@Dependency`.
Use a fresh `.live()` inside each test's `withDependencies` operation. Direct stateless
closure-valued live values, computed properties, unproven actor captures, source ambiguity,
and recognizable lexical shadows do not produce findings. Same-named accessible globals in
other supplied test files, related nominal member shadows, and selective imports are treated
as ambiguous because target/module identity is not available. Conditional capture and conditional
test references are unproven. This syntax-only analysis cannot resolve imported overloads, type
aliases, compilation choices, or module-qualified test references. Supply the relevant interface,
implementation, and tests together.

Use `--format json` for findings and counts (`provenSingletonTypes`, `candidateReferences`,
`unprovenReferences`). Findings are advisory by default; `--fail-on-findings` returns exit 1
only when there are findings. An unproven reference alone is not a failure and does not mean
the reference is safe. Invalid arguments, unreadable inputs, or invalid Swift syntax return 2.
The command reads sources without changing them and deliberately does not use the per-file lint
cache. It is separate from `dependency-audit` so singleton evidence never changes endpoint
injection counts.

## Compiler build-cost audit (opt-in)

Profiling actual compiler work and detecting risky source structures are different tasks.
Run a separate profiling build of the Swift targets you want to inspect, with one or more of these
frontend flags:

```text
-Xfrontend -debug-time-function-bodies
-Xfrontend -debug-time-expression-type-checking
-Xfrontend -warn-long-function-bodies=100
-Xfrontend -warn-long-expression-type-checking=100
```

Capture compiler text output (stdout and stderr), then audit it against the exact source checkout
used in that build:

```bash
my-tca-linter build-cost-audit \
  --root /path/to/project \
  --log compiler-timings.log \
  --log second-build.log \
  --threshold-ms 100
```

The default threshold is 100 ms, inclusive. Paths in the logs must be absolute within the supplied
source root or relative to that root. The command can run on Linux using saved logs; it does not
invoke the compiler, change sources, or enable profiling in ordinary lint/builds.

The JSON report ranks measured locations, identifying their enclosing syntactic Reducer and whether
they are inside a `Reduce` call. `reducerSummaries` groups above-threshold observations by relative
file path and qualified reducer name, reporting the maximum function-body and expression time
separately. Extensions in other files remain separate. Repeated observations of the same path, line,
column and category use the maximum, never a sum. Function-body and expression timings overlap and must not be added
together. Counts distinguish raw records, deduplicated records, rejected paths, unmatched locations
and unrecognized diagnostics; above-threshold unmatched evidence has its own list. Generated or
external source paths are not attributed to user-authored reducers. Missing files, stale locations and
unresolved contexts are not evidence of a fast build. Invalid inputs or no recognizable timings
exit 2; a valid report is advisory, even when it includes slow locations.

These are compiler **type-check** measurements, not end-to-end build times: they exclude other
work such as dependency resolution, macro processing not included in the timed operation, SIL and
LLVM code generation, and incremental build scheduling. Use the same checkout and compiler
configuration when comparing builds. Consult the
[Swift compiler performance guide](https://github.com/swiftlang/swift/blob/swift-6.2-RELEASE/docs/CompilerPerformance.md).
Scope profiling flags to the intended targets rather than changing flags on every dependency or
on regular production builds.

## Rules

| Rule ID | Severity | Description |
|---------|----------|-------------|
| `tca-binding-anti-pattern` | error | Flags `Binding(get:set:)` whose `set:` closure calls `send()` or `store.send()` in a TCA View |
| `tca-view-store-send` | error | Flags direct `store.send(...)` calls inside TCA Views |
| `tca-no-action-as-function` | error | Flags `return .send(...)` used to call another case of the same Reducer's `Action` as if it were a function |
| `tca-view-reducer-same-file` | error | Flags a single file that declares both a SwiftUI `View` and a TCA Reducer |
| `tca-run-single-dependency-call` | error | Flags a `.run` effect that performs more than one UseCase/Client call inside a TCA Reducer |
| `tca-action-case-convention` | error | Flags root Reducer `Action` cases that are neither a category (`view`/`internalAction`/`delegate`), a child Reducer scope, a presentation, nor the `BindableAction` binding requirement |
| `tca-explicit-reduce-types-in-composition` | error | Requires explicit typing for large inferred `Reduce` closures composed with `.ifLet` |
| `tca-state-deterministic-defaults` | error | Flags direct wall-clock Date and random UUID defaults on stored reducer State properties |
| `tca-reducer-macro-legacy-arguments` | warning | Flags deprecated `@Reducer(state:/action:)` syntax |
| `tca-reducer-macro-public-extension` | error | Requires explicit access on `@Reducer` enums directly inside public extensions |

### tca-binding-anti-pattern

In TCA, `@Bindable` + `BindingAction` + `BindingReducer()` lets you bind store state directly with `$store.xxx`. Using `Binding(get:set:)` with a `send()` call in the `set:` closure bypasses this mechanism and should be replaced.

Detected in files that contain `@ViewAction` or `StoreOf<`.

```swift
// ❌ error
Toggle(
    "Enabled",
    isOn: Binding(
        get: { store.isEnabled },
        set: { store.send(.view(.toggled($0))) }
    )
)

// ✅
Toggle("Enabled", isOn: $store.isEnabled)
```

### tca-view-store-send

In TCA Views, actions must be dispatched via the `send(_:)` function provided by `@ViewAction`. Calling `store.send(...)` directly bypasses the `@ViewAction` wrapper.

**Detected in:**
- `struct X: View` — explicit `View` conformance
- `struct XxxView` — type name ending with `"View"`
- `extension XxxView` — extension on a `*View`-named type

Also flags `store?.send(...)` and `store!.send(...)`.

```swift
// ❌ error
struct CounterView: View {
    var body: some View {
        Button("Increment") {
            store.send(.view(.incrementTapped))
        }
    }
}

// ✅
@ViewAction(for: CounterReducer.self)
struct CounterView: View {
    @Bindable var store: StoreOf<CounterReducer>

    var body: some View {
        Button("Increment") {
            send(.incrementTapped)
        }
    }
}
```

### tca-no-action-as-function

In TCA, `Action` represents a state transition, not a callable function. Returning `.send(...)` from one `case` of a `Reduce` to trigger another `case` of the *same* Reducer is an anti-pattern — it turns the action log into noise for what is really a plain function call.

Sending to a genuinely different destination is legitimate and is not flagged:
- `.send(.delegate(...))` — a child-to-parent delegate notification.
- `.send(.child(...))` where `child` is scoped to another Reducer via `Scope`, `.ifLet`, or `.forEach` in the same `body` — a parent-to-child action forward.

To avoid false positives, a violation is only reported when there is positive evidence that the sent case is a sibling case of the same Reducer's own `Action` — either it's declared in a nested `Action` enum, or matched by a `case .caseName` pattern in the same `Reduce` switch. When this can't be determined, nothing is reported. Only a directly-returned `.send(...)` is inspected; a send wrapped in a combinator (e.g. `return .merge(.send(.a), .send(.b))`) is not unwrapped and is not flagged.

```swift
// ❌ error
case .someAction:
    return .send(.internal(.updateState))

case .internal(.updateState):
    state.value = newValue
    return .none

// ✅
case .someAction:
    state.value = newValue
    return .none

// ✅ forwarding to a Scoped child Reducer
case .someButtonTapped:
    return .send(.timeline(.refresh))

// ✅ delegate notification to the parent
case .closeButtonTapped:
    return .send(.delegate(.didClose))
```

### tca-view-reducer-same-file

The TCA architecture convention keeps a feature's View and its Reducer in separate files (`FooView.swift` / `FooReducer.swift`). Co-locating them couples the UI and the state machine and lets the file grow into a hard-to-navigate blob. When a single file declares both, a diagnostic is reported on **each** Reducer declaration.

**A View is:**
- `struct X: View` / `class X: View` — exact `View` conformance
- `extension X: View` — an extension adding `View` conformance

`View` is matched by exact token equality, so `ViewModifier`, a type merely *named* `FooView` without conformance, and custom `SomethingView` protocols are **not** treated as Views.

**A Reducer is:** a type with the `@Reducer` attribute, a type conforming to `Reducer`/`ReducerProtocol`, or an `extension` adding such conformance.

Files with only Views, or only Reducers — no matter how many, including a parent `@Reducer` with a nested `@Reducer enum Destination`/`Path` — are not flagged.

```swift
// ❌ error — FooView.swift declares both
struct FooView: View {
    var body: some View { ... }
}

@Reducer
struct FooReducer {
    // ...
}

// ✅ split across two files
// FooView.swift
struct FooView: View {
    var body: some View { ... }
}

// FooReducer.swift
@Reducer
struct FooReducer {
    // ...
### tca-run-single-dependency-call

A `.run` effect should orchestrate a *single* dependency call. Composing several UseCase/Client calls (fetch, then track, then sync, ...) inside the Reducer's effect leaks business logic into the Reducer — the composition, its ordering, and its error handling belong in a UseCase the Reducer calls once. Keeping `.run` down to one call keeps the Reducer a thin dispatcher and makes the composed behavior independently testable.

Analyzed only inside types that look like a TCA Reducer (`@Reducer`-attributed, `Reducer`/`ReducerProtocol`-conforming, or an `extension` of such a type in the same file). A dependency call site is a call whose immediate receiver is an identifier ending in `Client` or `UseCase` (e.g. `userClient.fetch()`, `self.authUseCase.login()`). Calls to `send(...)`, `clock.sleep(...)`, `Task.sleep(...)`, and the `.run` call itself are not dependency calls. Each distinct call expression counts once, so a call inside a loop or a `for await x in client.stream()` sequence is a single site. Nested closures within the same `.run` (`Result { }`, `withTaskGroup { }`, ...) are inspected, but a nested `.run` is analyzed independently. When a single `.run` contains two or more dependency call sites, the second and each subsequent site is flagged.

**Known limitation:** detection is name-based on the `Client`/`UseCase` suffix. A dependency not following this convention is not detected (a false negative), which is the safe direction — this linter prefers missed detections over false positives.

```swift
// ❌ error
return .run { send in
    let user = try await userClient.fetch()
    try await analyticsClient.track(user)  // second dependency call in one .run
}

// ✅ compose the calls inside a UseCase
return .run { send in
    let user = try await profileUseCase.loadAndTrack()
    await send(.loaded(user))
}
```

### tca-action-case-convention

A root Reducer `Action` should be a router, not a place to accumulate domain events directly. Every event belongs to one of three categories, each declared in its own nested enum: `view` (user intent), `internalAction` (effect results and other self-directed events) and `delegate` (notifications to the parent). A case declared straight on the root `Action` — instead of inside one of these three nested enums — breaks that split and makes the action log ambiguous about who sent what.

A case on the root `Action` is allowed when any of the following holds:

1. **Category** — the case name is one of `category_case_names` (default `view` / `internalAction` / `delegate`) and it has exactly one associated value.
2. **Child Reducer scope** — its single associated value is a `Foo.Action`, an `IdentifiedAction<...>` / `IdentifiedActionOf<...>`, or a `StackAction<...>` / `StackActionOf<...>`.
3. **Presentation** — its single associated value is a `PresentationAction<...>`. Both a scoped child Reducer (`PresentationAction<Destination.Action>`) and a plain, non-Reducer enum driving `.ifLet(\.$alert, action:)` (`PresentationAction<Alert>`) are legitimate, so the wrapped type is deliberately not inspected further.
4. **Binding** — its single associated value is a `BindingAction<...>`. `BindableAction` requires this case to live on the root `Action`, so it cannot be moved into a category enum.
5. **Extra allowance** — the case name is listed in `additional_allowed_case_names`, an escape hatch for project-specific exceptions that cannot be expressed by a payload type.

Only root Reducer `Action` enums are inspected (the nested `ViewAction` / `InternalAction` / `DelegateAction` enums, and `Action` enums that are not nested in a Reducer at all, are left alone).

```swift
// ❌ error — a domain event sitting directly on the root Action
enum Action {
    case view(ViewAction)
    case internalAction(InternalAction)
    case delegate(DelegateAction)
    case fetchResponse(Result<[Item], any Error>)  // should live in InternalAction
}

// ✅ every non-scope, non-binding case lives in one of the three category enums
enum Action: BindableAction {
    case view(ViewAction)
    case internalAction(InternalAction)
    case delegate(DelegateAction)
    case binding(BindingAction<State>)
    case destination(PresentationAction<Destination.Action>)

    enum ViewAction { case onAppear }
    enum InternalAction { case fetchResponse(Result<[Item], any Error>) }
    enum DelegateAction { case finished }
}
```

Configure via YAML when a project spells the categories differently or needs project-specific exceptions:

```yaml
rules:
  tca-action-case-convention:
    category_case_names: ["view", "internal", "delegate"]
    additional_allowed_case_names: ["legacy"]
```

### tca-explicit-reduce-types-in-composition

An inferred `Reduce` closure and a long chain of generic child reducer modifiers can put a large
expression into the Swift constraint solver. Explicit state/action types create a typing boundary
without changing child routing, ordering, or effect behavior.

The default **error** fires for an inferred closure in a recognizable Reducer context when either:

- At least **6** contiguous TCA-shaped `.ifLet(stateKeyPath, action: actionKeyPath)` calls follow it.
- At least **3** such calls follow it and its largest direct switch of the closure's action
  parameter has **40** or more arms.

Counts are syntactic: a comma-separated pattern list or default counts as one arm; inner
switches, unrelated calls, and separate expressions are not added together. Only `Reduce` and
`ComposableArchitecture.Reduce` calls in a named `@Reducer` or Reducer-conforming type (or its
recognizable same-file extension) are inspected. Fully explicit generic arguments, fully typed closure
parameters, typed function references, and standalone closures are not flagged. Type placeholders
(`_`) still require inference and do not count as explicit typing.

```swift
// In a composition meeting the thresholds:
Reduce { state, action in
    // ...
}
.ifLet(\.child, action: \.child) { Child() }
// ...more .ifLet modifiers

// Prefer explicit State and Action types appropriate to this Reduce:
Reduce<State, Action> { state, action in
    // same logic
}
.ifLet(\.child, action: \.child) { Child() }
// ...same modifiers in the same order
```

A typed helper such as `Reduce<State, Action>(handleAction)` is another option. Do not convert a
composed reducer into a direct `reduce(into:action:)` implementation or reorder child modifiers
just to silence lint: those changes can alter reducer composition. This rule has no autofix.

Individual defaults can be overridden with positive thresholds and an explicit severity:

```yaml
rules:
  tca-explicit-reduce-types-in-composition:
    args:
      min_modifier_chain: 6
      min_large_switch_modifier_chain: 3
      min_action_switch_cases: 40
      severity: error
```

This is a conservative, SwiftSyntax-only structural rule, not a type-checker's prediction.
It skips obvious local shadows but does not perform semantic symbol or overload resolution,
resolve type aliases or computed key paths, recognize other modifier kinds, or inspect cross-file
reducer extensions. The thresholds identify candidate inference patterns;
passing the rule does not guarantee a fast compile. The separate `build-cost-audit` command
consumes actual compiler measurements.

### tca-state-deterministic-defaults

A reducer's stored State defaults should not directly sample the wall clock or generate a random
identifier. Otherwise independently constructed expected and actual states can differ, even when
a test injects a date or UUID dependency. The rule recognizes `Date()`, `UUID()`, `Date.now`,
their Foundation-qualified forms, and `.now` with an explicit Date or Foundation.Date annotation.

Only direct nonstatic stored properties in a recognizable reducer's State (including a
same-file reducer extension or explicitly observable state nested in a recognizable reducer) are
checked. Explicit initializer arguments, fixed literals, injected values, indirect expressions,
and computed properties are not flagged. Unqualified Foundation names require a Foundation
import, and obvious lexical shadows withhold a diagnostic. This does not resolve imported
overloads, aliases, or arbitrary initializer expressions.

```swift
// ❌
@Reducer
struct Editor {
    @ObservableState
    struct State {
        var createdAt = Date.now
        let id = UUID()
    }
}

// ✅ supply values created at the dependency boundary
@Reducer
struct Editor {
    @ObservableState
    struct State {
        var createdAt: Date
        let id: UUID
    }
    // Construct State using injected date/uuid dependencies in the caller.
}
```

The rule has no autofix because the appropriate injection boundary and initializer call sites are
application-specific. Set `severity: warning` under the rule's YAML `args` for advisory use.

### tca-reducer-macro-legacy-arguments

Warns on the deprecated TCA `@Reducer(state:/action:)` overload. It checks actual argument
labels on an imported or explicitly module-qualified TCA macro, not occurrences in comments,
strings, or nested argument expressions. Obvious local macro shadows are ignored. Preserve the
generated conformances when moving them to explicit extensions:

```swift
// ❌ (warning by default)
@Reducer(state: .equatable, action: .sendable)
enum Destination {
    case detail(Detail)
}

// ✅
@Reducer
enum Destination {
    case detail(Detail)
}

extension Destination.State: Equatable {}
extension Destination.Action: Sendable {}
```

Legacy projects can adopt the default advisory warning without breaking existing code, then
choose `args: { severity: error }` after migration. No autofix is provided because preserving
the intended conformance and visibility requires source context.

### tca-reducer-macro-public-extension

The TCA macro inspects the reducer enum's own access modifiers when synthesizing members. An
enum with only inherited public visibility from an enclosing extension can synthesize internal
members and fail protocol conformance. Declare the intended visibility explicitly:

```swift
// ❌
public extension Portal {
    @Reducer
    enum Destination {
        case detail(Detail)
    }
}

// ✅
public extension Portal {
    @Reducer
    public enum Destination {
        case detail(Detail)
    }
}
```

The rule detects only an imported or module-qualified TCA macro on an implicit-access enum directly
inside a public extension. It does not flag explicitly declared access, other declaration kinds,
nested types with different access, or nonpublic extensions. No autofix is supplied; the intended
access may not be public API. The default is error and YAML `args: { severity: warning }` is
supported.

## Usage

### Run the linter

```bash
swift run --package-path /path/to/my-tca-linter swift-ast-lint /path/to/your/Sources
```

### Apply auto-fixes

```bash
swift run --package-path /path/to/my-tca-linter swift-ast-lint /path/to/your/Sources --fix
```

### Configure via YAML

Place a `.my-tca-linter.yml` in the root of your project:

```yaml
rules:
  tca-view-store-send:
    include:
      - "Sources/**"
    exclude:
      - "**/*Generated.swift"
```

> [!NOTE]
> Prior to `0.5.0` the default config file was `.swift-ast-lint.yml`, shared with other `swift-ast-lint`-based linters (e.g. [my-swift-linter](https://github.com/Ryu0118/my-swift-linter)). If you have an existing `.swift-ast-lint.yml` written for `my-tca-linter`, rename it to `.my-tca-linter.yml`, or keep the old name and pass it explicitly with `--config .swift-ast-lint.yml`.

## Developing lint rules

Before adding or changing a rule, read and follow the SwiftASTLint dependency's
[rule-creator skill](https://github.com/Ryu0118/swift-ast-lint/tree/main/skills/rule-creator)
from the resolved package revision (`.build/checkouts/swift-ast-lint/skills/rule-creator/SKILL.md`).
It covers rule enumeration, test-first red/green development, false-positive and boundary
coverage, diagnostic messages, and verification of effective YAML configuration.

## Requirements

- Swift 6.2+
- macOS 15+ or supported Linux distributions

## License

MIT
