# fleet published <owner/repo> <dir> [<since>]: writes what a repository
# published on GitHub since <since> (anything `date -d` reads; 2 days ago by
# default) to files in <dir>, for a leak check to read, such as `fleet
# leak-check <checkout> <dir>/*`: a file for each issue and pull request
# updated since then, with its title and body, and a pull request's branch,
# commits (author, committer and message), reviews and the lines it adds;
# and comments.txt, every comment and review comment written or edited
# since then. It reads only what GitHub shows anyone, and needs no fleet.
# Exits 2 when it can't read any of it, so its files are then no record.
set -eEuo pipefail
trap 'exit 2' ERR
usage="usage: fleet published <owner/repo> <dir> [<since>]"
repo=${1:?$usage}
dir=${2:?$usage}
[[ $repo =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || {
  echo "$repo isn't <owner>/<repo>" >&2
  exit 2
}
since=$(date -u -d "${3:-2 days ago}" +%Y-%m-%dT%H:%M:%SZ)
mkdir -p "$dir"

# list <path>: every page of a GitHub list, as one JSON array.
list() {
  local pages
  pages=$(gh_json "$1" --paginate --slurp)
  jq -e 'if all(.[]; type == "array") then add // [] else error("not a list") end' <<<"$pages"
}

items=$(list "repos/$repo/issues?state=all&since=$since&per_page=100")
comments=$(list "repos/$repo/issues/comments?since=$since&per_page=100")
reviewComments=$(list "repos/$repo/pulls/comments?since=$since&per_page=100")
{
  jq -r '.[] | "== comment \(.id) on #\(.issue_url | split("/") | last)", .body // ""' <<<"$comments"
  jq -r '.[] | "== review comment \(.id) on #\(.pull_request_url | split("/") | last)", .body // ""' <<<"$reviewComments"
} >"$dir/comments.txt"

rows=()
read_lines rows jq -c '.[]' <<<"$items"
pulls=0
for item in "${rows[@]}"; do
  n=$(jq -r .number <<<"$item")
  if ! jq -e .pull_request <<<"$item" >/dev/null; then
    jq -r '"== issue #\(.number)", .title, "== body", .body // ""' <<<"$item" >"$dir/issue-$n.txt"
    continue
  fi
  pulls=$((pulls + 1))
  pr=$(gh_json "repos/$repo/pulls/$n")
  commits=$(list "repos/$repo/pulls/$n/commits?per_page=100")
  reviews=$(list "repos/$repo/pulls/$n/reviews?per_page=100")
  diff=$(gh api -H "Accept: application/vnd.github.diff" "repos/$repo/pulls/$n") || {
    echo "couldn't read pull request #$n's diff: $(head -c 300 <<<"$diff")" >&2
    exit 2
  }
  {
    jq -r '"== pull request #\(.number)", .title, "== body", .body // ""' <<<"$item"
    jq -r '"== branch", .head.ref' <<<"$pr"
    jq -r '.[] | "== commit \(.sha[:12])", "\(.commit.author.name) <\(.commit.author.email)>",
      "\(.commit.committer.name) <\(.commit.committer.email)>", .commit.message' <<<"$commits"
    jq -r '.[] | select((.body // "") != "") | "== review \(.id)", .body' <<<"$reviews"
    echo "== lines added"
    grep '^+' <<<"$diff" || true
  } >"$dir/pull-$n.txt"
done
echo "published on $repo since $since: ${#rows[@]} issues and pull requests ($pulls pull requests), $(jq length <<<"$comments") comments, $(jq length <<<"$reviewComments") review comments, in $dir"
