# Bash Script

Write or edit a bash script following IPF conventions and the style.ysap.sh guide.

---

## Shebang

Always use `env` so the script works regardless of where bash is installed:

```bash
#!/usr/bin/env bash
```

Never hardcode `/bin/bash` unless targeting a specific locked environment.

---

## Usage block

Every script must have a `usage()` function using a heredoc, and must call it when `-h` or `--help` is passed. This ensures tooling (Automator, CI, other scripts) can introspect the interface.

```bash
usage() {
	cat <<-EOF
	Usage: ${0##*/} [options] <required-arg>

	Description of what this script does.

	Options:
	  -h, --help      show this help message
	  -v, --verbose   enable verbose output
	  -o, --output    output directory (default: .)
	EOF
}

while [[ $# -gt 0 ]]; do
	case $1 in
		-h|--help) usage; exit 0 ;;
		-v|--verbose) verbose=true ;;
		-o|--output) output=$2; shift ;;
		*) break ;;
	esac
	shift
done
```

Use `${0##*/}` (parameter expansion) rather than `$(basename "$0")` to avoid forking.

---

## Error handling — no `set -euo pipefail`

Do **not** use `set -e`, `set -u`, `set -o pipefail`, or the common `set -euo pipefail` block.

Rationale: `set -e` exits on any non-zero return, including intentional failures and conditionals. This causes subtle, hard-to-debug behaviour. Handle errors explicitly instead.

```bash
# wrong
set -euo pipefail

# right — check explicitly where it matters
cd /some/path || { echo "error: could not cd to /some/path" >&2; exit 1; }
```

The `|| exit` or `|| { ...; exit 1; }` pattern makes error intent visible and local.

---

## Conditionals — use `[[ ]]`

Always use `[[ ... ]]`, never `[ ... ]` or `test`:

```bash
# wrong
[ -d /etc ]
test -d /etc

# right
[[ -d /etc ]]
```

Use `(( ))` for arithmetic comparisons:

```bash
# wrong
if [[ $a -gt $b ]]; then

# right
if ((a > b)); then
```

Block statements: `then` on the same line as `if`, `do` on the same line as `while`:

```bash
if [[ -n $foo ]]; then
	...
fi

while read -r line; do
	...
done < file
```

---

## Variables

- Lowercase for local/script variables; uppercase only for constants or exported env vars.
- Always use `local` inside functions.
- Do not use `declare -i`, `let`, or `readonly`.
- Use `declare` only for associative arrays.

```bash
# wrong
declare -i count=0
let count++
readonly MAX=10
TMPFILE=/tmp/foo

# right
count=0
((count++))
max=10
export TMPFILE=/tmp/foo
```

---

## Quoting

- Double quotes for strings with variable or command substitution.
- Single quotes for literals.
- Variables in `[[ ]]` do not require quotes (no word-splitting). Variables passed to commands do.

```bash
name='dave'                 # literal — single quotes
greeting="hello, $name"     # interpolation — double quotes

if [[ -n $name ]]; then     # [[ ]] — no quotes needed
	echo "$name"            # echo — quotes needed
fi
```

---

## Prefer bash builtins over external commands

Avoid forking when bash can do it natively:

```bash
# wrong
prog=$(basename "$0")
no_nums=$(echo "$name" | sed 's/[0-9]//g')

# right
prog=${0##*/}
no_nums=${name//[0-9]/}
```

Use `$(...)` for command substitution (never backticks). Use `{1..n}` or `(( ))` loops instead of `seq`. Don't parse `ls` — use globs or `while read` loops instead.

---

## Arrays

Use bash arrays instead of space-delimited strings:

```bash
# wrong
files='a.mp4 b.mp4 c.mp4'
for f in $files; do ...

# right
files=(a.mp4 b.mp4 c.mp4)
for f in "${files[@]}"; do ...
```

---

## Streaming line-by-line data

Use `while read -r` instead of `for` over command output:

```bash
# wrong — reads all into memory, breaks on spaces
for line in $(cat file); do ...

# right — streams, handles spaces correctly
while IFS= read -r line; do
	echo "$line"
done < file
```

---

## Functions

No `function` keyword. All variables must be `local`:

```bash
# wrong
function greet {
	msg="hello $1"   # global leak
	echo "$msg"
}

# right
greet() {
	local msg="hello $1"
	echo "$msg"
}
```

---

## Never use `eval`

There is no valid use case. Use arrays, indirect expansion, or proper quoting instead.

---

## Formatting

- Indent with **tabs**.
- Max line length: **80 columns**.
- No trailing semicolons (except inside `case` blocks and control-flow one-liners where required).
- No more than one blank line in a row.

---

## Reference

Full style guide: https://style.ysap.sh/  
Source: https://github.com/bahamas10/bash-style-guide
