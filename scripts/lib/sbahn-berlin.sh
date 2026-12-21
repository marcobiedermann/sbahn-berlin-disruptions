#!/usr/bin/env bash
# shellcheck disable=SC2154 # jq_common comes from lib/common.sh
# S-Bahn Berlin adapter. Source it after lib/common.sh, do not run it.
#
# build_sbahn_events <api-url> <saved-response|""> <now> <days> <lines-json> <stations-json> <segments-json> <topology-file>
#   Prints the events JSON array on stdout; exits non-zero via die on any failure.
#   An empty saved-response means: query the GraphQL API at <api-url>.
#   <lines-json> and <stations-json> are JSON arrays of line labels and station names.
#   <segments-json> is an array of [from, to] station names; <topology-file> is data/sbahn-lines.json
#   (only read when there are segments). Warnings about unresolvable stretches go to stderr.
#   Call it inside $(...): it removes its temp file in the subshell's EXIT trap.

# Station titles and queries are compared case-insensitively without the "S "/"S+U "/"U " prefix.
norm_def='def norm: gsub("Ä"; "ä") | gsub("Ö"; "ö") | gsub("Ü"; "ü") | ascii_downcase | sub("^(s\\+u|s|u) +"; "");'

# Segment matching. A line is {title, ring, names}: its stations in route order, normalised.
# A stretch is the set of edges (unordered station pairs) between two stations of a line; a ring line
# takes the shorter way round (both ways on a tie). Needs norm_def.
read -r -d '' segment_def <<'JQ' || true
  def has($n): (.names | index($n)) != null;
  def edgeKey($x; $y): [$x, $y] | sort | join("|");
  def toEdges($names): . as $p | [range(0; ($p | length) - 1) | edgeKey($names[$p[.]]; $names[$p[. + 1]])];
  def nodePaths($a; $b):
    (.names | index($a)) as $i | (.names | index($b)) as $j | (.names | length) as $n
    | if .ring then
        ((($j - $i) % $n + $n) % $n) as $fwd | ($n - $fwd) as $back
        | [ (if $fwd <= $back then [range(0; $fwd + 1) | ($i + .) % $n] else empty end),
            (if $back <= $fwd then [range(0; $back + 1) | (($i - .) % $n + $n) % $n] else empty end) ]
      else [[range([$i, $j] | min; ([$i, $j] | max) + 1)]]
      end;
  def stretchEdges($a; $b): . as $l | [nodePaths($a; $b)[] | toEdges($l.names)] | add;
  def stretchNodes($a; $b): . as $l | [nodePaths($a; $b)[][] | $l.names[.]];
  def lineEdges:
    .names as $names
    | ([range(0; $names | length)] | toEdges($names)) + (if .ring then [edgeKey($names[-1]; $names[0])] else [] end);
  def titleStops: split("<>") | map(split(">")[]) | map(split("/")[]) | map(gsub("^ +| +$"; "") | norm);

  # The edges, stations and lines of the stretch between the two stations of a segment, over every line serving both.
  def segmentInfo($topo):
    . as [$a, $b] | ($a | norm) as $na | ($b | norm) as $nb
    | [$topo[] | select(has($na) and has($nb))] as $common
    | ([$common[] | stretchEdges($na; $nb)] | add) as $edges
    | { edges: $edges,
        nodes: ([$common[] | stretchNodes($na; $nb)] | add | unique),
        touching: [$topo[] | select(lineEdges | any(. as $e | $edges | any(. == $e))) | .title] };

  # Station names mentioned anywhere in a title, as whole words ("Kein Halt in Wollankstraße in Fahrtrichtung Norden").
  def tok: gsub("[,;.()/<>]"; " ") | gsub(" +"; " ") | gsub("^ | $"; "");
  def mentioned($topo):
    (" \(.title | norm | tok) ") as $padded
    | [$topo[].names[] | select(. as $n | $padded | contains(" \($n | tok) "))] | unique;

  # What a consequence covers: {edges} for a stretch, {stops} for single stops, or {unresolved} when no known station is named.
  # Stretch stops are looked up on the consequence's own lines first, then on every line. A title that is not a plain
  # stretch falls back to the known stations it mentions.
  def stretchOf($topo):
    (.title | titleStops) as $stops | [.lines[].title] as $own
    | (if ($stops | length) < 2 then null
       else
         [ range(0; ($stops | length) - 1) as $k
           | $stops[$k] as $a | $stops[$k + 1] as $b
           | [$topo[] | select(has($a) and has($b))] as $both
           | [$both[] | select(.title as $t | $own | any(. == $t))] as $onOwn
           | (if ($onOwn | length) > 0 then $onOwn else $both end)
           | if length == 0 then null else [.[] | stretchEdges($a; $b)] | add end ]
       end) as $parts
    | if $parts != null and ($parts | all(. != null)) then {edges: ($parts | add)}
      elif ($stops | length) == 1 and ($topo | any(has($stops[0]))) then {stops: $stops}
      else (mentioned($topo)) as $m | if ($m | length) > 0 then {stops: $m} else {unresolved: true} end
      end;

  # Whether a consequence touches a segment. With an unresolvable stretch any line sharing track with the segment counts.
  def touchesSegment($segments; $stretch; $lineTitles):
    $segments | any(
      . as $g
      | if $stretch.unresolved then $lineTitles | any(. as $t | $g.touching | any(. == $t))
        elif $stretch.stops then $stretch.stops | any(. as $x | $g.nodes | any(. == $x))
        else $stretch.edges | any(. as $e | $g.edges | any(. == $e))
        end);
JQ

fetch_sbahn() {
  local api_url="$1" out="$2" graphql_query request headers status
  command -v curl >/dev/null || die "curl is required"
  # shellcheck disable=SC2016 # $language is a GraphQL variable, not a shell one
  graphql_query='query Consequences($language: Language!) {
    consequences(language: $language) {
      id effect title updated
      task { id }
      periods { id title type dateStart dateEnd }
      lines { id title link }
    }
    lines { id title }
    stations { id title consequences { id } }
  }'
  request="$(jq -n -c --arg query "$graphql_query" '{query: $query, variables: {language: "GERMAN"}}')"
  headers="$(mktemp)"
  # No --fail: on an HTTP error the status, headers and body are needed to see why (--debug).
  status="$(curl --silent --show-error --location --max-time 30 --retry 2 --retry-delay 5 \
    --request POST "$api_url" \
    --header 'content-type: application/json' \
    --header 'accept: application/json' \
    --header 'origin: https://sbahn.berlin' \
    --header 'referer: https://sbahn.berlin/' \
    --header 'user-agent: Mozilla/5.0 (compatible; sbahn-berlin-disruptions)' \
    --data "$request" \
    --dump-header "$headers" \
    --output "$out" --write-out '%{http_code}')" || { rm -f "$headers"; die "could not fetch $api_url"; }
  if [[ "$status" =~ ^[45] ]]; then
    echo "debug: HTTP $status from $api_url" >&2
    if [ "${debug:-0}" = 1 ]; then
      echo "debug: response headers:" >&2
      tr -d '\r' < "$headers" | sed 's/^/debug:   /' >&2
      echo "debug: response body (first 40 lines):" >&2
      head -n 40 "$out" | sed 's/^/debug:   /' >&2
    fi
    rm -f "$headers"
    die "could not fetch $api_url (HTTP $status)"
  fi
  rm -f "$headers"
}

build_sbahn_events() {
  local api_url="$1" input="$2" now="$3" days="$4" wanted="$5" queries="$6" segments="$7" topology="$8"
  local unknown known station_errors station_ids api_error segment_errors events

  if [ -z "$input" ]; then
    # Not local: the EXIT trap runs after this function has returned.
    fetched="$(mktemp)"
    trap 'rm -f "$fetched"' EXIT
    fetch_sbahn "$api_url" "$fetched"
    input="$fetched"
  fi
  if ! jq -e '((.errors // []) | length == 0) and (.data.consequences | type == "array")' "$input" >/dev/null 2>&1; then
    api_error="$(jq -r '.errors[0].message? // empty' "$input" 2>/dev/null || true)"
    die "input is not a valid API response${api_error:+: $api_error}"
  fi

  unknown="$(jq -r --argjson wanted "$wanted" '(.data.lines | map(.title)) as $known | ($wanted - $known)[]' "$input")"
  if [ -n "$unknown" ]; then
    known="$(jq -r '.data.lines | map(.title) | join(", ")' "$input")"
    die "unknown line(s): $(echo "$unknown" | paste -sd, -). Known lines: $known"
  fi

  station_errors="$(jq -r --argjson queries "$queries" "$norm_def"'
    .data.stations as $all
    | $queries[]
    | . as $q | ($q | norm) as $n
    | [$all[] | select(.title | norm == $n)] as $exact
    | if ($exact | length) == 1 then empty
      elif ($exact | length) > 1 then
        "ambiguous station \"\($q)\" matches: \($exact | map(.title) | join(", "))"
      else
        ([$all[] | select(.title | norm | contains($n)) | .title]) as $near
        | "unknown station \"\($q)\"" + (if ($near | length) > 0 then ". Did you mean: \($near | join(", "))" else "" end)
      end
  ' "$input")"
  [ -z "$station_errors" ] || die "$station_errors"

  if [ "$segments" != "[]" ]; then
    [ -f "$topology" ] || die "topology file not found: $topology (create it with scripts/refresh-topology.sh)"
    jq -e 'type == "array" and length > 0 and all(.[]; (.stations | type == "array") and has("title"))' "$topology" >/dev/null 2>&1 \
      || die "topology file is not valid: $topology"
    segment_errors="$(jq -r --argjson segments "$segments" "$norm_def$segment_def"'
      [.[] | {title, ring, names: (.stations | map(norm))}] as $topo
      | $segments[]
      | . as [$a, $b] | ($a | norm) as $na | ($b | norm) as $nb
      | def serving($n): [$topo[] | select(has($n)) | .title] | join(", ");
        def unknown($q; $n):
          ([$topo[].names[] | select(contains($n))] | unique) as $near
          | "unknown S-Bahn station \"\($q)\"" + (if ($near | length) > 0 then ". Did you mean: \($near | join(", "))" else "" end);
        if $na == $nb then "a segment needs two different stations, got \"\($a)>\($b)\""
        elif ([$topo[] | select(has($na))] | length) == 0 then unknown($a; $na)
        elif ([$topo[] | select(has($nb))] | length) == 0 then unknown($b; $nb)
        elif ([$topo[] | select(has($na) and has($nb))] | length) == 0 then
          "no line serves both \($a) and \($b). \($a): \(serving($na)). \($b): \(serving($nb))"
        else empty end
    ' "$topology")"
    [ -z "$segment_errors" ] || die "$segment_errors"
  fi

  station_ids="$(jq -c --argjson queries "$queries" "$norm_def"'
    [$queries[] | norm] as $names
    | [.data.stations[] | select(.title | norm | . as $t | $names | any(. == $t)) | .id]
  ' "$input")"

  # The API also links a station to consequences that only mention it in the alternative-route text,
  # so a station counts as affected only if it is a whole stop name in the consequence title.
  [ "$segments" != "[]" ] || topology=/dev/null
  events="$(
  TZ=Europe/Berlin jq -c --argjson wanted "$wanted" --argjson stationIds "$station_ids" --arg now "$now" --argjson days "$days" \
    --argjson segments "$segments" --slurpfile topologyFile "$topology" "$jq_common$norm_def$segment_def"'
    def namedIn($title):
      ($title | titleStops) as $stops
      | (.title | norm) as $n | $stops | any(. == $n);
    # One occurrence per day for a daily window: the window is the time of day of the period
    # start and end, and the last window ends at the period end.
    def occurrences:
      if .p.type == "REPEATING_DAILY" then
        (.p.dateStart | wallclock) as $s
        | (.p.dateEnd | wallclock) as $e
        | ($s % 86400) as $from
        | ($e % 86400) as $to
        | (if $to <= $from then 86400 else 0 end) as $wrap
        | ($s - $from) as $firstDay
        | (($e - $e % 86400 - $wrap - $firstDay) / 86400 | floor + 1) as $days
        | if $days < 1 then {c, p, start: $s, end: $e}
          else range(0; $days) as $k
            | {c, p, start: ($firstDay + $k * 86400 + $from), end: ($firstDay + $k * 86400 + $to + $wrap)}
          end
      else
        {c, p, start: (.p.dateStart | wallclock), end: (.p.dateEnd | wallclock)}
      end;


    def effects: {
      NO_SERVICE: "Kein Zugverkehr",
      NO_STOP: "Halt entfällt",
      REPLACEMENT: "Ersatzverkehr",
      SHUTTLE_SERVICE: "Pendelverkehr",
      SPECIAL: "Besonderheit",
      TACT_CHANGE: "Taktänderung",
      TRAIN_SERVICE_CHANGED: "Zugangebot geändert"
    };

    .data as $d
    | ([($topologyFile[0] // [])[] | {title, ring, names: (.stations | map(norm))}]) as $topo
    | ($segments | map(segmentInfo($topo))) as $segmentInfos
    | ($now | fromdateiso8601) as $nowEpoch
    | wallclockAt($nowEpoch) as $horizonStart
    | wallclockAt($nowEpoch + $days * 86400) as $horizonEnd
    | [ $d.consequences[]
        | . as $c
        | [$d.stations[] | select(.consequences | any(.id == $c.id)) | select(namedIn($c.title))] as $namedStations
        | (stretchOf($topo)) as $stretch
        | ((([.lines[].title] | map(select(. as $t | $wanted | any(. == $t)))) | length > 0)
            or ($namedStations | any(.id as $i | $stationIds | any(. == $i)))) as $viaWatch
        | touchesSegment($segmentInfos; $stretch; [.lines[].title]) as $viaSegment
        | select($viaWatch or $viaSegment)
        | ($c + {unresolved: (($stretch.unresolved // false) and ($viaWatch | not))}) as $cu
        | .periods[]
        | {c: $cu, p: .}
        | occurrences
        | select(.end > $horizonStart and .start < $horizonEnd) ]
    | map(
        .c as $c | .p as $p
        | ($c.lines | map(.title)) as $lineTitles
        | [$d.stations[] | select(.consequences | any(.id == $c.id)) | select(namedIn($c.title)) | .title] as $stations
        | ($c.updated | utc) as $updated
        | (.start | local) as $start
        | ($c.title | gsub("<>"; "⇄") | gsub(">"; "→")) as $title
        | {
            start: .start, end: .end,
            allDay: false,
            uid: "\($c.id)-\($p.id)-\($start[0:8])@sbahn-berlin-disruptions",
            dtstamp: $updated,
            summary: (($lineTitles | join("/")) + " · " + $title + " · " + (effects[$c.effect] // $c.effect)),
            description:
              ([ "Zeitraum: \($p.title)",
                 "Linien: \($lineTitles | join(", "))" ]
               + (if ($stations | length) > 0 then ["Bahnhöfe: \($stations | join(", "))"] else [] end)
               + (if $c.unresolved then ["Strecke nicht ermittelt: der Titel passt auf keine bekannte Strecke, die Linie berührt aber die Fahrt."] else [] end)
               + (if $c.task.id then ["Details: https://sbahn.berlin/fahren/bauen-stoerung/bauen/\($c.task.id)/auswirkung/\($c.id)/"] else [] end)
               + [ "Mehr: \($c.lines | map(.link) | join(", "))",
                   "Stand: \($updated | sub("^(?<d>[0-9]{4})(?<m>[0-9]{2})(?<day>[0-9]{2})T(?<h>[0-9]{2})(?<mi>[0-9]{2})(?<s>[0-9]{2})Z$"; "\(.d)-\(.m)-\(.day)T\(.h):\(.mi):\(.s)Z"))" ]
              ) | join("\n"),
            order: [0, ($c.id | tonumber), ($p.id | tonumber)],
            unresolved: (if $c.unresolved then "\($c.id) \($c.title)" else null end)
          }
      )
  ' "$input"
  )"

  jq -r '[.[] | .unresolved | select(. != null)] | unique[] | "warning: stretch of consequence \(.) is not on any known line; included because its line shares track with a segment"' <<<"$events" >&2
  jq -c 'map(del(.unresolved))' <<<"$events"
}
