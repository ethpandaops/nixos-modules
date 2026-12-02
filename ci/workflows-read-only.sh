# workflows-read-only <repository root>: every workflow in the repository's
# .github/workflows can only read. A fleet whose deploy branches move from
# outside GitHub Actions (lib.mkFleet's ci.writer = "external") holds all of
# them to it, hand-written ones as well as generated ones: any one workflow
# that can push or read a secret is a way for a runner to move a host.
#
# Each *.yaml and *.yml fails when it doesn't parse as YAML, when it has no
# top-level permissions (the repository's default token permissions apply
# then, which may be write), when a permissions value anywhere is write-all
# or grants write (or anything other than read or none) to a scope, or when
# it reads a secret: the secrets context in any expression, however it's
# spaced or cased, or a secrets key (below), or when it uses a YAML merge
# key (<<), which yq reads differently from the spec and GitHub may read
# differently again. No workflow at all fails too: there'd be nothing
# checked. On a pass it says how many it read.
usage() {
  echo "usage: workflows-read-only <repository root>" >&2
  exit 2
}
[ "$#" = 1 ] || usage
dir=$1/.github/workflows
[ -d "$dir" ] || {
  echo "FAIL no $dir: nothing to check, and that's a failure, not a pass"
  exit 1
}
# find's status first: a directory it can't read is no empty list.
found=$(find "$dir" -maxdepth 1 \( -name '*.yaml' -o -name '*.yml' \) ! -type d) || {
  echo "FAIL couldn't list $dir"
  exit 1
}
files=()
[ -z "$found" ] || mapfile -t files < <(sort <<<"$found")
[ "${#files[@]}" -gt 0 ] || {
  echo "FAIL no workflows in $dir: nothing to check, and that's a failure, not a pass"
  exit 1
}

# What's wrong with one workflow's permissions, a line each, from its
# documents as yq gives them in JSON.
# shellcheck disable=SC2016 # jq's $p, $at and $v
permissions='
  if length != 1 then
    "is no workflow: it holds \(length) YAML documents, not one"
  elif (.[0] | type) != "object" then
    "is no workflow: \(.[0] | type) at its top level, where a map belongs"
  else
    .[0]
    | (select(has("permissions") | not)
        | "has no top-level permissions, so the repository default token permissions apply, which may be write"),
      (paths as $p
        | select($p[-1] == "permissions")
        | ($p | map(tostring) | join(".")) as $at
        | getpath($p) as $v
        | if $v == "read-all" then empty
          elif $v == "write-all" then "\($at) is write-all"
          elif ($v | type) != "object" then "\($at) is \($v | tojson), not read-all or a map of scopes"
          else $v | to_entries[]
            | select(.value != "read" and .value != "none")
            | if .value == "write" then "\($at).\(.key) is write"
              else "\($at).\(.key) is \(.value | tojson), not read or none" end
          end)
  end'

# Where one workflow reads a secret, a line each. GitHub's expression syntax
# ignores whitespace between tokens and the case of context names, so this
# reads the parsed values, not lines of text: the secrets context named
# anywhere inside a ${{ }} expression (which may span lines, as in a run
# block) or in an if condition, which is an expression without one, and any
# secrets key (secrets: inherit, secrets handed to a reusable workflow, or a
# workflow_call's own). A property that happens to be called secrets
# (inputs.secrets) isn't the context; a context name inside a string literal
# counts anyway, which only ever fails a workflow that could have passed.
# An expression ends at the first }} outside a string literal: a literal
# may hold }} (format() escapes braces by doubling them), and quotes double
# to escape (\x27 is the quote, which this shell string can't hold). A ${{
# that never closes can't be read, and fails.
# shellcheck disable=SC2016 # jq's $p, $s and $at
secrets='
  def context: test("(^|[^A-Za-z0-9_.-])secrets([^A-Za-z0-9_-]|$)"; "i");
  def expr: "\\$\\{\\{((?:\\x27(?:[^\\x27]|\\x27\\x27)*\\x27|[^\\x27}]|\\}(?!\\}))*)\\}\\}";
  select(length == 1 and (.[0] | type) == "object")
  | .[0]
  | (paths(strings) as $p
      | getpath($p) as $s
      | ($p | map(tostring) | join(".")) as $at
      | (([$s | scan(expr; "g") | .[0] | select(context)]
          + (if $p[-1] == "if" and ($s | context) then [$s] else [] end))[]
          | "names a secret in \($at): \(gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ") | .[0:80])"),
        (select($s | gsub(expr; "") | contains("${{"))
          | "has a ${{ in \($at) that never closes, so its expression can\u0027t be read")),
    (paths | select(.[-1] == "secrets")
      | "\(map(tostring) | join(".")) is a secrets key: it hands secrets to a workflow or declares them")'

err=$(mktemp)
failed=0
for f in "${files[@]}"; do
  name=.github/workflows/${f##*/}
  problems=()
  # explode: a value behind a YAML anchor counts where it's used.
  if ! doc=$(yq -o json -I 0 'explode(.)' "$f" 2>"$err"); then
    echo "FAIL $name: doesn't parse as YAML: $(head -n 1 "$err")"
    failed=1
    continue
  fi
  # A merge key's map is dropped or merged depending on how it's written
  # and on yq's flags, so what's checked may not be what GitHub runs.
  if ! merges=$(yq '[.. | key | select(. == "<<")] | length' "$f" 2>"$err"); then
    echo "FAIL $name: couldn't look for YAML merge keys: $(head -n 1 "$err")"
    failed=1
    continue
  fi
  if grep -qv '^0$' <<<"$merges"; then
    problems+=("uses a YAML merge key (<<), whose result this check can't be sure of: write the keys out")
  fi
  if ! found=$(jq -rs "$permissions" <<<"$doc"); then
    echo "FAIL $name: couldn't read its permissions"
    failed=1
    continue
  fi
  [ -z "$found" ] || mapfile -t -O "${#problems[@]}" problems <<<"$found"
  if ! found=$(jq -rs "$secrets" <<<"$doc"); then
    echo "FAIL $name: couldn't read its expressions"
    failed=1
    continue
  fi
  [ -z "$found" ] || mapfile -t -O "${#problems[@]}" problems <<<"$found"
  for p in "${problems[@]}"; do
    echo "FAIL $name: $p"
    failed=1
  done
done
rm -f "$err"
[ "$failed" = 0 ] || exit 1
echo "${#files[@]} workflows, each read-only, naming no secret"
