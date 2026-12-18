# xtext2ts

Generates the tree-sitter grammar (`tree-sitter-lf/grammar.js`) from the
official Lingua Franca grammar,
[`LinguaFranca.xtext`](https://github.com/lf-lang/lingua-franca/blob/master/core/src/main/java/org/lflang/LinguaFranca.xtext).
Following the upstream grammar keeps the parser in step with `lfc` instead of
drifting as a hand-written copy would.

It is a development tool: the plugin ships the generated grammar and parser,
so users never run it.

## Usage

Python 3.12+, standard library only. Run it from the repository root:

```sh
python3 -m xtext2ts --xtext LinguaFranca.xtext --output tree-sitter-lf/grammar.js
(cd tree-sitter-lf && npx tree-sitter-cli@0.25.10 generate --abi 14)
```

Without `--output` (or with `--dry-run`) the grammar goes to stdout.

The upstream release the grammar follows is pinned in `.lf-upstream-version`,
and the SHA-256 of its `LinguaFranca.xtext` in `.xtext-grammar-sha256`. To get
that exact file:

```sh
curl -fsSL "https://raw.githubusercontent.com/lf-lang/lingua-franca/$(cat .lf-upstream-version)/core/src/main/java/org/lflang/LinguaFranca.xtext" -o LinguaFranca.xtext
sha256sum LinguaFranca.xtext   # compare with .xtext-grammar-sha256
```

## How it works

| Module | Role |
| --- | --- |
| `tokenizer.py` | Splits the `.xtext` file into tokens |
| `parser.py` | Recursive-descent parser for the Xtext rules (into `ast.py` nodes) |
| `codegen.py` | Turns a rule body into a tree-sitter expression |
| `naming.py` | Rule names: `PascalCase` → `snake_case`, plus fixed renames (`Model` → `source_file`, …) |
| `overrides.py` | Everything that cannot be translated mechanically (below) |
| `emitter.py` | Puts generated and overridden rules together into `grammar.js` |

The translation of Xtext constructs:

| Xtext | tree-sitter |
| --- | --- |
| `'keyword'` | `'keyword'` |
| `Rule` | `$.rule` |
| `[Type]` (cross-reference) | `$.identifier` |
| `feature=X`, `feature+=X` | `field('feature', X)` (renamed or dropped via `FIELD_RENAMES`) |
| `flag?='kw'` | `optional('kw')` |
| `X?` / `X*` / `X+` | `optional` / `repeat` / `repeat1` |
| `A \| B` | `choice(A, B)` |
| `X (',' X)*` | `commaSep1(X)` |
| `A & B` (unordered) | `seq(optional(A), optional(B))` |
| `=>` predicates, `{Type}` actions | dropped |

## Overrides

Xtext describes an ANTLR (LL) parser and tree-sitter is GLR, with its own
lexer, so part of the grammar is written by hand in `overrides.py`. For LF
v0.13.0, of the 92 Xtext rules 34 are translated, 30 replaced and 28 skipped
(inlined or not needed); of the 90 rules in `grammar.js`, 56 are hand-written.
The generator keeps the grammar's structure, names and fields aligned with
upstream; the overrides carry the parts where tree-sitter needs a different form.

- `SKIP_RULES`: terminals and intermediate rules that tree-sitter does not
  need (`ReactorDecl`, `Variable`, `Port`, …: inlined into their parents).
- `REPLACE_RULES`: complete hand-written rules. These are the terminals as
  regexes (identifiers, numbers, strings, paths) and the core of the language
  (reactor, reaction, connection, …), where the Xtext form is ambiguous for
  tree-sitter or gives an awkward tree for the queries.
- `EXTRA_RULES`: rules that do not exist in Xtext, such as comments and
  `trigger_list`/`effect_list`.
- `PRECEDENCE`, `FIELD_RENAMES`, `RULE_ORDER`, `GRAMMAR_META`: precedences,
  field names, the order of rules in the output, and the grammar-level
  `externals`/`extras`/`word`/`inline`/`conflicts`.

The contents of `{= … =}` (target code) are not parsed: the external scanner
`tree-sitter-lf/src/scanner.c` returns them as one `_code_body` token, which
the queries inject into the target language.

## Updating to a new LF release

`grammar.js` is never edited by hand: change `overrides.py` (or the
generator) and regenerate.

- **Weekly**, the *Sync Tree-sitter Grammar* workflow fetches the latest LF
  release, regenerates the grammar and parser, and parses every upstream test
  program (`.lf` and `.ulf`). It opens a pull request when everything parses
  and fails, listing the files that do not parse, when something doesn't.
- **On every push**, CI regenerates from the pinned grammar and fails if
  `tree-sitter-lf/` differs from what is committed (so generated files can't
  go stale), then parses the upstream test programs again.

When a new release breaks parsing, the usual fix is a new or adjusted
`REPLACE_RULES` entry. Then check that `queries/lf/*.scm` still use valid node
types (`nvim --headless -u NONE -i NONE -l tests/run.lua` tests every query).
