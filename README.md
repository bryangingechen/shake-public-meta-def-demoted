# `lake shake` bug: needed `public meta import` demoted to `meta import`

Minimal, dependency-free reproduction of a `lake shake --fix` bug that produces
a header that no longer compiles. Originally observed in mathlib CI on
`Mathlib/Tactic/DuplicateDecls.lean` (shake demoted
`public import ImportGraph.Lean.Environment` to `meta import ImportGraph.Lean.Environment`,
after which the file failed to build).

Toolchain: `leanprover/lean4:v4.33.0-rc1` (also reproduces on `v4.32.0-rc1`;
`Lake/CLI/Shake.lean` is identical in both).

## The pattern

A **`public meta def`** transitively calls a **private** meta helper in the
same module, and that helper references a (non-`meta`) declaration from
another module:

```lean
-- Dep.lean
module

public def helper (n : Nat) : Nat := n + 1
```

```lean
-- Main.lean
module

public meta import Dep

meta section

private def priv (n : Nat) : Nat := helper n  -- private meta helper

public def pub (n : Nat) : Nat := priv n      -- public meta def

end
```

Because `pub` is a *public* meta def, its transitive meta body (including
`priv`'s body) is re-exported, so `helper` must be publicly accessible to
downstream modules: the `public meta import Dep` is required, and the file
does not compile without it.

## Reproduction 1 (2 files, plain `--fix`)

```
$ lake build            # succeeds
$ lake shake --fix Main
  remove #[public meta import Dep]
  add #[meta import Dep]
$ lake build            # now FAILS:
error: Main.lean:9:11: Invalid public `meta` definition `pub`, `helper` is not
accessible here; consider adding `public meta import Dep`
```

## Reproduction 2 (3 files, exact mathlib CI flag set)

With mathlib's CI flags (`--add-public --keep-implied --keep-prefix --fix`),
repro 1 is rescued by `--add-public`, because the *original* import closure
contained `Dep` at `public meta` level (`Shake.lean` line ~522 checks
`transDepsOrig` for the `metaPub` kind).

In mathlib the original import was a plain `public import` (the comptime IR of
the referenced decl arrived through a *different, private* transitive path —
`Mathlib.Init → … → ImportGraph.Imports`, which has
`public meta import ImportGraph.Lean.Environment`). `MainCI.lean` models this
with a third module `Mid.lean` (`public meta import Dep`):

```lean
-- MainCI.lean (original, compiles)
public import Dep   -- provides *public* (runtime) visibility
import Mid          -- provides comptime IR of Dep privately
```

```
$ lake build            # succeeds
$ lake shake --add-public --keep-implied --keep-prefix --fix MainCI
  remove #[public import Dep, import Mid]
  add #[meta import Dep]
$ lake build            # now FAILS:
error: MainCI.lean:9:11: Invalid public `meta` definition `pub`, `helper` is not
accessible here; consider adding `public meta import Dep`
```

This is the exact shape of the mathlib CI failure (`public import X` replaced
by `meta import X`, where `public meta import X` was needed).

## A/B control

Making `priv` public makes the bug disappear: `lake shake Main` then proposes
no changes, confirming that the *privacy* of the same-module meta helper is
the trigger.

## Mechanism

`calcNeeds` in `Lake/CLI/Shake.lean` computes required import visibility *per
declaration*:

- `priv` is private meta (`NeedsKind.metaPriv`); visiting its body records
  `Dep` as needed at **`metaPriv`**.
- `pub` is public meta (`NeedsKind.metaPub`), but its body only references
  the same-module `priv`, and `visitExpr` skips same-module references
  (`if j != i then …`), so `pub` never contributes a `metaPub` need for `Dep`.

Net recorded need is `metaPriv` only, so shake writes `meta import Dep`. But a
`public meta def` re-exports the bodies of the private meta helpers it calls,
so everything in that transitive meta body must be *publicly* meta-accessible
downstream — the compiler enforces this in `checkMeta`
(`Lean/Compiler/LCNF/Visibility.lean`), producing the build error.

**The bug:** shake does not propagate the exported status of a public meta def
through the same-module private meta helpers it transitively calls. For meta
code, reachability from a public meta def should promote the needs contributed
by those private helpers to `metaPub`. (For non-meta private helpers the
current same-module skip is correct: they do not re-export their dependencies.)

## Candidate fix (upstream)

In `calcNeeds`, don't skip same-module *meta* references outright: propagate
visibility so that a `metaPub` decl promotes the transitive meta closure of the
private meta helpers it references to `metaPub`. Equivalently, as a post-pass:
for each public meta decl, union `metaPub` onto the needs contributed by
private meta helpers reachable from it. Restrict strictly to meta declarations.
