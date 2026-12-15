# Read only the oldest actionable supervisor wake identity. The payload is used
# only to exclude a declared external wait; it is never printed.
BEGIN { FS = "\t" }
function declared_external_pause(kind, payload) {
  return kind == "stale" \
    && payload ~ /^stale: .*\(paused [0-9]+s, awaiting external - declared (pause,|paused\))/
}
NF >= 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ \
  && !declared_external_pause($3, $5) {
  if (!found || $2 < seq) {
    found = 1
    seq = $2
    epoch = $1
  }
}
END { if (found) print epoch "\t" seq }
