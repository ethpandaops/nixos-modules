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
# its text names a secret: secrets.<name>, secrets[...], secrets: inherit,
# or the whole secrets context, as in toJSON(secrets) or ${{ secrets }}. No workflow at all
# fails too: there'd be nothing checked. On a pass it says how many it read.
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
  if ! found=$(jq -rs "$permissions" <<<"$doc"); then
    echo "FAIL $name: couldn't read its permissions"
    failed=1
    continue
  fi
  [ -z "$found" ] || mapfile -t problems <<<"$found"
  # The text, comments included: a reference anywhere is one to look at.
  # grep exits 1 when nothing matches and 2 when it couldn't read.
  status=0
  refs=$(grep -nE 'secrets[[:space:]]*[.[),}]|secrets:[[:space:]]*inherit' "$f") || status=$?
  case "$status" in
  0)
    while IFS= read -r line; do
      text=${line#*:}
      problems+=("names a secret on line ${line%%:*}: ${text#"${text%%[![:space:]]*}"}")
    done <<<"$refs"
    ;;
  1) ;;
  *) problems+=("couldn't read its text") ;;
  esac
  for p in "${problems[@]}"; do
    echo "FAIL $name: $p"
    failed=1
  done
done
rm -f "$err"
[ "$failed" = 0 ] || exit 1
echo "${#files[@]} workflows, each read-only, naming no secret"
