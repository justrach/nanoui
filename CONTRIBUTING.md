# Contributing

nanoui ships the same public App API on macOS, iOS, Linux, Windows and
Android. Features that land on the first host and stay silent elsewhere
are how [#489–#527](docs/ROOT_CAUSES.md) clustered. The default path is
to add a host-contract row *before* the implementation, so a missing host
fails the next compile.

## A new public App / Options feature

```sh
zig build new-feature -- --name foo --kind app-fn
zig build new-feature -- --name foo --kind app-fn --write
# known gap on every host until you implement (a row and a test, no stubs):
zig build new-feature -- --name foo --kind app-fn --issue 123 --write
```

That writes:

1. A row in `src/host_contract.zig`. Default cells are `.yes`. The next
   `zig test` / `zig build` greps every `**/app.zig` (via `@embedFile`, so
   a Mac checkout still fails if Linux is missing the ident).
2. Stubs on each host App (or Options), unless `--issue` marks them all
   `.unsupported`: a host with the ident must be `.yes`. Window stacking lives in
   `src/ios/app_stack.zig` so `src/ios/app.zig` has headroom for a stub.
   If a host file would exceed 600 lines, the scaffold skips it and you
   put the method in a sibling file, and alias it on `App`
   (`pub const foo = sibling.foo;`): the contract counts that too.
3. `src/ui/tests_<name>.zig` and an import from `src/ui/ui.zig`. Expand
   it with role / name / focus once the feature has UI.

A dry-run of that flow (`parityProbe`, then deleted) showed:

- A missing host fails *this* compile. Before `src/ios/app.zig` was
  split, it sat at 597 lines, `--write` skipped it, and `host_contract`
  errored `ios App is missing parityProbe`.
- Stubs are `pub fn name(self: *App) void`. Real signatures (errors,
  extra args) have to be edited by hand.
- The stub lands at the top of `App` (valid Zig, odd next to fields).
- `--kind` accepts `app-fn` or `app_fn`.

A host that cannot implement the feature yet sets
`.{ .unsupported = ISSUE }` (or `.na = "why"` for an intentional
absence) in the same PR. Host-only helpers go in `private_fns`, not the
feature table.

Then:

```sh
zig fmt src tools build.zig
zig build lines
zig build platform
zig build test -Dtest-filter=foo
sh tools/check-security.sh
```

Behavioral gaps that still compile (a stub that returns `Unsupported`,
a shader that ignores `time`) stay in `tools/platform_matrix.zig`.

## Widgets

Every interactive widget gets a headless Tester test for a name, a role,
and keyboard focus (`src/ui/tests_widget_a11y.zig` is the pattern).
Known holes use `expect_issue.open` with the issue number.

## Pull requests

Use `.github/PULL_REQUEST_TEMPLATE.md`. Do not show windows or drive the
developer’s screen; tests go through `ui.Tester` and `--nanoui-snapshot`.
No C / Objective-C / Java shims, no `@cImport`. Every file ≤ 600 lines.
Zig 0.17.0, `zig fmt`.
