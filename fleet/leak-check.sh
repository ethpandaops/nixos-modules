# fleet leak-check <public checkout> [file...]: checks what's about to go
# public, such as a pull request to a public repository, for anything of
# this fleet's: the lines a branch adds, its commit messages and their
# authors and committers, from base to HEAD, the branch's name, and the
# files given (a pull request's title and body, a review comment, or what
# `fleet published` wrote). Exits 1 on any of the fleet's names (fleet,
# repository, hosts, pools), the addresses (IPv6 by their /64), MACs and
# drives (by-id serials, models and EUIs, facter's serials) clusters/
# records, public IPv4 addresses but the few providers publish for
# everyone, the endpoints fleet.nix points hosts at, fleet.nix's leakCheck
# terms and patterns (in any case, as GitHub reads a repository's name),
# and agent thread trailers and links. Exits 2 when it can't read what it
# checks: a clean result means it read everything.
#
#   FLEET_LEAK_BASE=origin/main fleet leak-check ...   another base (origin/master)
set -euo pipefail
# The person's git settings change what git prints (colour codes before a
# diff's "+", line numbers before a grep match, an external diff instead of
# git's), and a check reading that finds nothing: git here reads only the
# repositories' own settings.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
here=$(git rev-parse --show-toplevel 2>/dev/null) || die "run this inside a fleet repository"
checkout=${1:?usage: fleet leak-check <public checkout> [file...]}
shift
base=${FLEET_LEAK_BASE:-origin/master}
# Relative to where it's run, before this moves to the fleet's root.
checkout=$(cd "$checkout" && pwd) || exit 2
files=()
for f in "$@"; do
  [ -r "$f" ] || {
    echo "can't read $f" >&2
    exit 2
  }
  files+=("$(cd "$(dirname "$f")" && pwd)/$(basename "$f")")
done
set -- "${files[@]}"
cd "$here"
[ -f fleet.nix ] || die "$here has no fleet.nix: run this inside a fleet repository"

git -C "$checkout" rev-parse --verify -q "$base" >/dev/null || {
  echo "$checkout has no $base: fetch it, or set FLEET_LEAK_BASE" >&2
  exit 2
}

fleet_load
# Addresses a provider publishes in its own documentation for all its
# customers, which a module may name (static-network's resolvers): never a
# fleet's own, so never a hit, nor a term derived from clusters/. Exact
# addresses, each with its source: an IPv6 one clusters/ lists still gives
# its /64, so its neighbours block. One joins this list as a reviewed
# change of its own, never to let a single run through.
# Each is written out whole, so this line names only published addresses.
#   Hetzner's recursive name servers, IPv4 and IPv6:
#   https://docs.hetzner.com/robot/dedicated-server/general-information/recursive-name-servers
published='^(185\.12\.64\.1|185\.12\.64\.2|2a01:4ff:ff00::add:1|2a01:4ff:ff00::add:2)$'

# An IPv6 address, as written in a file or a text, its last 32 bits in
# hextets or as a dotted IPv4 address (2001:db8:0:0:0:0:192.0.2.1). It
# starts at a hextet, as a global address does, and takes one group more
# than an address has, so a word, a port or a colon joined to it by a
# colon comes along whole, for net64 to set aside.
ipv6='[0-9a-f]{1,4}(:[0-9a-f]{0,4}){2,8}((\.[0-9]{1,3}){3})?(/[0-9]{1,3})?'
# net64 [nets file]: reads IPv6 addresses one a line and prints each global
# unicast one's /64 spelled out (2001:db8:0:0), or, given a file of those,
# reads "<line>:<address>" hits and prints the ones whose /64 is in it. So a
# host's /64 matches however an address in it is written, and only that
# /64. A prefix shorter than /64 is a network, not an address, and is skipped.
# With PUBLISHED set, a hit whose address, in its canonical spelling
# (RFC 5952), matches that pattern isn't printed, however it was written.
net64() {
  awk -v nets="${1:-}" '
    # n64 <hit>: the /64 of the hit, or, when the hit is no global unicast
    # address, of what it is without its first part, its last or both: a
    # word or a port a colon joins to an address, or a colon after it. It
    # sets canon to that address in its canonical spelling.
    function n64(a,   p, b, out) {
      p = 128
      if (index(a, "/")) { p = substr(a, index(a, "/") + 1) + 0; a = substr(a, 1, index(a, "/") - 1) }
      if (p < 64) return ""
      a = tolower(a)
      if ((out = addr64(a)) != "") return out
      b = a; sub(/^[^:]*:/, "", b)
      if ((out = addr64(b)) != "") return out
      b = a; sub(/:[^:]*$/, "", b)
      if ((out = addr64(b)) != "") return out
      sub(/^[^:]*:/, "", b)
      return addr64(b)
    }
    function addr64(a,   l, r, nl, nr, L, R, G, H, O, i, k, g, out, rs, run, best, bl) {
      # A dotted IPv4 tail is the last two hextets.
      if (index(a, ".")) {
        i = match(a, /:[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/)
        if (!i) return ""
        split(substr(a, i + 1), O, ".")
        for (k = 1; k <= 4; k++) if (O[k] + 0 > 255) return ""
        a = substr(a, 1, i) sprintf("%x:%x", O[1] * 256 + O[2], O[3] * 256 + O[4])
      }
      if (index(a, "::")) {
        l = substr(a, 1, index(a, "::") - 1); r = substr(a, index(a, "::") + 2)
        if (index(r, "::")) return ""
      } else { l = a; r = "" }
      nl = l == "" ? 0 : split(l, L, ":"); nr = r == "" ? 0 : split(r, R, ":")
      if (index(a, "::") ? nl + nr > 7 : nl != 8) return ""
      k = 0
      for (i = 1; i <= nl; i++) G[++k] = L[i]
      for (i = 1; i <= 8 - nl - nr; i++) G[++k] = "0"
      for (i = 1; i <= nr; i++) G[++k] = R[i]
      for (i = 1; i <= 8; i++) if (G[i] !~ /^[0-9a-f]+$/ || length(G[i]) > 4) return ""
      if (length(G[1]) != 4 || G[1] !~ /^[23]/) return ""
      for (i = 1; i <= 8; i++) { g = G[i]; sub(/^0+/, "", g); H[i] = g == "" ? "0" : g }
      out = H[1] ":" H[2] ":" H[3] ":" H[4]
      # The longest run of two or more zero hextets, the first of equals, is "::".
      run = 0; bl = 0
      for (i = 1; i <= 8; i++)
        if (H[i] == "0") { if (!run++) rs = i; if (run > bl) { bl = run; best = rs } } else run = 0
      canon = ""
      if (bl >= 2) {
        for (i = 1; i < best; i++) canon = canon (i > 1 ? ":" : "") H[i]
        canon = canon "::"
        for (i = best + bl; i <= 8; i++) canon = canon H[i] (i < 8 ? ":" : "")
      } else for (i = 1; i <= 8; i++) canon = canon (i > 1 ? ":" : "") H[i]
      return out
    }
    BEGIN { if (nets != "") while ((getline n < nets) > 0) mine[n] = 1 }
    nets == "" { n = n64($0); if (n != "") print n; next }
    {
      n = n64(substr($0, index($0, ":") + 1))
      if (n != "" && n in mine && (ENVIRON["PUBLISHED"] == "" || canon !~ ENVIRON["PUBLISHED"])) print
    }'
}

terms=$(mktemp)
nets=$(mktemp)
trap 'rm -f "$terms" "$nets"' EXIT
{
  jq -r '.name, .repository, .repoName' "$FLEET_FLEET"
  # Hosts by directory and configuration name, and pools.
  jq -r 'keys[], .[].name' "$FLEET_INVENTORY"
  find clusters -path '*/pools/*.nix' -printf '%f\n' | sed 's/\.nix$//'
  # What clusters/ records about the hardware and network.
  git grep -h -o -I -E '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' -- clusters | grep -v -E "$published" || true
  git grep -h -o -I -i -E '\b[0-9a-f]{2}(:[0-9a-f]{2}){5}\b' -- clusters || true
  git grep -h -o -I -E '\b[A-Z0-9]{2}[0-9A-Z]{8,18}\b' -- 'clusters/*.nix' 'clusters/**/*.nix' | grep -E '[0-9]' | grep -E '[A-Z]' || true
  # Drives by their /dev/disk/by-id names: each part of 8 or more with a
  # digit in it (serial, model, EUI, WWN). \b doesn't split
  # MODEL_SERIAL_1, so the pattern above misses these.
  git grep -h -o -I -E 'by-id/[A-Za-z0-9._:-]+' -- clusters |
    awk -F'[-_.]' '{ sub(/^by-id\//, ""); for (i = 1; i <= NF; i++) if (length($i) >= 8 && $i ~ /[0-9]/) print $i }' || true
  # And every serial a nixos-facter report records.
  find clusters -name facter.json -exec jq -r '.. | .serial? | strings | select(test("^[A-Za-z0-9._-]+$") and test("[0-9]"))' {} + || {
    echo "couldn't read the serials in clusters/' facter.json reports" >&2
    exit 2
  }
  # The endpoints fleet.nix points hosts at.
  jq -r '(.tailnet.loginServer?, ((.logs // {})[] | .endpoint), ((.metrics // {})[] | .url)) | select(. != null) | sub("^https?://"; "") | sub("[/:].*"; "")' "$FLEET_FLEET"
  jq -r '.leakCheck.terms[]' "$FLEET_FLEET"
} | awk 'length($0) >= 4' | sort -u >"$terms"
[ -s "$terms" ] || {
  echo "no terms to look for: the fleet's names couldn't be read" >&2
  exit 2
}
# The /64 of each IPv6 address clusters/ records: another address in a
# host's /64 points at the host as well.
{ git grep -h -o -I -i -E "$ipv6" -- clusters || true; } | net64 | sort -u >"$nets"

patterns=$(jq -r '.leakCheck.patterns[]' "$FLEET_FLEET")
allow=$(jq -r '.leakCheck.allow[]' "$FLEET_FLEET")
# grep that can't compile one pattern matches none of them, and the scan's
# `|| true` would hide it: on no input a sound list exits 1, a broken one 2.
if [ -n "$patterns" ]; then
  status=0
  grep -E -f <(printf '%s\n' "$patterns") </dev/null || status=$?
  [ "$status" = 1 ] || {
    echo "fleet.nix leakCheck.patterns doesn't compile as extended regular expressions: fix it" >&2
    exit 2
  }
fi
ipv4='\b([0-9]{1,3}\.){3}[0-9]{1,3}\b'
# An agent's thread trailer or a link to a thread. ([D] keeps this file
# from matching itself.)
agent='[A-Za-z-]*Thread-I[D]:|/threads/T-[0-9a-f]{8}'
# An address a fleet host can never have, so its appearance is never a
# leak: loopback, the private, shared and link-local ranges, the IANA IPv4
# special-purpose registry (RFC 6890, which a deny list or an example may
# legitimately name) and multicast (RFC 5771). Every other address still
# flags, and a block joining this list is a reviewed change.
ip_ok='^(0\.|10\.|127\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|192\.0\.0\.|192\.0\.2\.|192\.31\.196\.|192\.52\.193\.|192\.88\.99\.|192\.168\.|192\.175\.48\.|198\.1[89]\.|198\.51\.100\.|203\.0\.113\.|2(2[4-9]|3[0-9]|4[0-9]|5[0-9])\.)'

# allowed [-i]: drops the "<line>:<match>" hits whose match is exactly an
# entry of fleet.nix leakCheck.allow (with -i, ignoring case), such as a
# pool called by a word that's in every English text. Exactly: an allowed
# "server" mustn't hide a host "server-01" that contains it.
allowed() {
  if [ -z "$allow" ]; then
    cat
    return
  fi
  ALLOW=$allow FOLD=${1:-} awk '
    function key(s) { return ENVIRON["FOLD"] == "-i" ? tolower(s) : s }
    BEGIN { n = split(ENVIRON["ALLOW"], a, "\n"); for (i = 1; i <= n; i++) ok[key(a[i])] = 1 }
    !(key(substr($0, index($0, ":") + 1)) in ok)'
}

fail=0
scan() {
  local label=$1 text hits
  text=$(cat)
  hits=$(
    {
      grep -n -o -i -F -f "$terms" <<<"$text" | allowed -i || true
      if [ -n "$patterns" ]; then
        grep -n -o -i -E -f <(printf '%s\n' "$patterns") <<<"$text" | allowed -i || true
      fi
      grep -n -o -E "$ipv4" <<<"$text" | IP_OK=$ip_ok PUBLISHED=$published awk -F: '$2 !~ ENVIRON["IP_OK"] && $2 !~ ENVIRON["PUBLISHED"]' || true
      grep -n -o -i -E "$ipv6" <<<"$text" | PUBLISHED=$published net64 "$nets" || true
      grep -n -o -i -E "$agent" <<<"$text" || true
    } | sort -t: -k1,1n -u
  )
  if [ -n "$hits" ]; then
    fail=1
    echo "LEAK in $label:"
    echo "$hits"
  fi
}

# Settings in the checkout's own .git/config still apply: --no-color and
# --no-ext-diff override those too.
added=$(git -C "$checkout" diff --no-color --no-ext-diff --no-textconv "$base...HEAD") || exit 2
messages=$(git -C "$checkout" log --format=%B "$base..HEAD") || exit 2
authors=$(git -C "$checkout" log --format='%an <%ae>%n%cn <%ce>' "$base..HEAD") || exit 2
# A detached HEAD pushes no branch by its name.
branch=$(git -C "$checkout" symbolic-ref -q --short HEAD) || branch=""
scan "lines added since $base" < <(grep '^+' <<<"$added" || true)
scan "commit messages since $base" <<<"$messages"
scan "commit authors and committers since $base" <<<"$authors"
[ -z "$branch" ] || scan "the branch's name" <<<"$branch"
for f in "$@"; do
  scan "file $f" <"$f"
done
if [ "$fail" = 0 ]; then
  echo "clean: $(grep -v '^+++ ' <<<"$added" | grep -c '^+' || true) added lines, $(git -C "$checkout" rev-list --count "$base..HEAD") commit messages and their authors, ${branch:+branch }${branch:-a detached HEAD}${*:+, $*}; $(wc -l <"$terms") terms, $(wc -l <"$nets") IPv6 /64s"
fi
exit "$fail"
