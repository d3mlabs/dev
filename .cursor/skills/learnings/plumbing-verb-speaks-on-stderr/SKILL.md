---
name: plumbing-verb-speaks-on-stderr
description: MUST be used when a dev verb's stdout is a value another program reads — `$(dev deps path …)`, the `dev cd` shell function's eval, `dev clone --path` — and the verb has anything else to say (a deprecation note, a hint, a progress line), or when routing such a verb's output through the Ui.
---

# A plumbing verb's stdout is its value; everything else it says goes to stderr

A verb whose output a shell captures prints the value and nothing else on
stdout, and takes an `out:`/`err:` pair (as `Dev::Cd::Accessor#resolve` and
`Dev::Clone::Accessor#run` do): a note, a deprecation, a hint goes to `err`.
The Ui is not the channel for it — both tiers (`UiImpl`, `NoUi`) write
stdout, and the plain tier is exactly what a pipe selects — so "deprecation
notes go through the Ui" does not apply to a plumbing verb, however the plan
phrases it for the porcelain ones.

Why: `path=$(dev deps path SML-server-linux64)` reads every stdout byte as
the path; a note beside it is a path that does not exist, failing in the
script's next line with no mention of dev.

```ruby
# WRONG: the alias's note rides the Ui, which the pipe's NoUi puts on stdout
@ui.note("deprecated: `dev deps path ficsit #{mod} #{operand}` …")
out.puts(path)

# RIGHT: the value alone on out; the note on err, where a `$(…)` never looks
def print_path(args, out: $stdout, err: $stderr)
  err.puts("deprecated: `dev deps path ficsit #{mod} #{operand}` — … `dev deps path #{target}`")
  out.puts(path)
end
```

The test asserts both streams: `out.string == "#{path}\n"` and the note on
`err`, so a later note cannot drift onto the value.

learned-from: dev#845 (`deps path <target>` with the ficsit alias's note), where the parent plan dev#836 prescribed the Ui for every deprecation note; `dev cd` and `dev clone --path` had each already taken the `out:`/`err:` pair for the same reason.
date: 2026-12-06
