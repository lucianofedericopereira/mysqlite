## Registers MySQL-compatible functions into SQLite via create_function.
{.warning[Deprecated]: off.}
import db_connector/db_sqlite
import db_connector/sqlite3 as sq3
import std/[strutils, math, times, md5, random, strformat, re, json]
import std/sha1 as sha1lib
import checksums/sha2 as sha2lib
import timezones as tzlib

# ---------------------------------------------------------------------------
# SQLite callback type aliases
# ---------------------------------------------------------------------------

type
  Ctx = sq3.Pcontext
  Val = sq3.PValue
  Args = sq3.PValueArg

proc getStr(v: Val): string =
  let p = sq3.value_text(v)
  if p == nil: "" else: $p

proc getInt(v: Val): int64 = sq3.value_int64(v)

proc retStr(ctx: Ctx, s: string) =
  sq3.result_text(ctx, s.cstring, s.len.int32, sq3.SQLITE_TRANSIENT)

proc retInt(ctx: Ctx, n: int64) = sq3.result_int64(ctx, n)
proc retNull(ctx: Ctx) = sq3.result_null(ctx)
proc retDbl(ctx: Ctx, d: float) = sq3.result_double(ctx, d)

# ---------------------------------------------------------------------------
# DATE_FORMAT(date, format)
# ---------------------------------------------------------------------------

proc mysqlFmtToNim(fmt: string): string =
  ## Map MySQL DATE_FORMAT codes to Nim times format tokens.
  var r = ""
  var i = 0
  while i < fmt.len:
    if fmt[i] == '%' and i + 1 < fmt.len:
      inc i
      case fmt[i]
      of 'Y': r.add("yyyy")
      of 'y': r.add("yy")
      of 'm': r.add("MM")
      of 'c': r.add("M")
      of 'd': r.add("dd")
      of 'e': r.add("d")
      of 'H': r.add("HH")
      of 'h', 'I': r.add("hh")
      of 'i': r.add("mm")
      of 'S', 's': r.add("ss")
      of 'p': r.add("tt")
      of 'M': r.add("MMMM")
      of 'b': r.add("MMM")
      of 'W': r.add("dddd")
      of 'a': r.add("ddd")
      of 'T': r.add("HH:mm:ss")
      of 'r': r.add("hh:mm:ss tt")
      of '%': r.add("%")
      else: r.add('%'); r.add(fmt[i])
    else:
      # Escape literal chars that conflict with Nim format tokens
      let ch = fmt[i]
      if ch in {'y','Y','M','d','h','H','m','s','f','t','z','Z','\''}:
        r.add("'"); r.add(ch); r.add("'")
      else:
        r.add(ch)
    inc i
  r

proc cbDateFormat(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let date = getStr(argv[0])
  let fmt  = getStr(argv[1])
  if date == "": retNull(ctx); return
  try:
    var dt: DateTime
    var parsed = false
    for layout in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
                   "yyyy-MM-dd", "HH:mm:ss"]:
      try: dt = parse(date, layout); parsed = true; break
      except: discard
    if not parsed: retStr(ctx, date); return
    let nimFmt = mysqlFmtToNim(fmt)
    retStr(ctx, dt.format(nimFmt))
  except:
    retStr(ctx, date)

# ---------------------------------------------------------------------------
# SUBSTRING_INDEX(str, delim, count)
# ---------------------------------------------------------------------------

proc cbSubstringIndex(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 3: retNull(ctx); return
  let s     = getStr(argv[0])
  let delim = getStr(argv[1])
  let count = int(getInt(argv[2]))
  if delim == "" or count == 0: retStr(ctx, ""); return
  if count > 0:
    var found = 0; var pos = 0
    while found < count:
      let f = s.find(delim, pos)
      if f < 0: retStr(ctx, s); return
      inc found; pos = f + delim.len
    retStr(ctx, s[0 ..< pos - delim.len])
  else:
    let n = -count
    var positions: seq[int]
    var pos = 0
    while true:
      let f = s.find(delim, pos)
      if f < 0: break
      positions.add(f); pos = f + delim.len
    if positions.len < n: retStr(ctx, s)
    else: retStr(ctx, s[positions[positions.len - n] + delim.len .. ^1])

# ---------------------------------------------------------------------------
# FIND_IN_SET(str, strlist)
# ---------------------------------------------------------------------------

proc cbFindInSet(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let needle = getStr(argv[0])
  let parts  = getStr(argv[1]).split(',')
  for i, p in parts:
    if p == needle: retInt(ctx, int64(i + 1)); return
  retInt(ctx, 0)

# ---------------------------------------------------------------------------
# FIELD(val, v1, v2, ...)
# ---------------------------------------------------------------------------

proc cbField(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retInt(ctx, 0); return
  let needle = getStr(argv[0])
  for i in 1 ..< argc:
    if getStr(argv[i]) == needle: retInt(ctx, int64(i)); return
  retInt(ctx, 0)

# ---------------------------------------------------------------------------
# FROM_UNIXTIME(ts [, format])
# ---------------------------------------------------------------------------

proc cbFromUnixtime(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  let ts = getInt(argv[0])
  let dt = fromUnix(ts).local()
  retStr(ctx, dt.format("yyyy-MM-dd HH:mm:ss"))

# ---------------------------------------------------------------------------
# UNIX_TIMESTAMP([date])
# ---------------------------------------------------------------------------

proc cbUnixTimestamp(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc == 0: retInt(ctx, getTime().toUnix()); return
  let s = getStr(argv[0])
  if s == "": retNull(ctx); return
  try:
    for layout in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"]:
      try: retInt(ctx, parse(s, layout).toTime().toUnix()); return
      except: discard
    retNull(ctx)
  except: retNull(ctx)

# ---------------------------------------------------------------------------
# DATEDIFF(date1, date2)
# ---------------------------------------------------------------------------

proc cbDatediff(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  try:
    let d1 = parse(getStr(argv[0]), "yyyy-MM-dd")
    let d2 = parse(getStr(argv[1]), "yyyy-MM-dd")
    retInt(ctx, (d1.toTime() - d2.toTime()).inDays())
  except: retNull(ctx)

# ---------------------------------------------------------------------------
# LPAD / RPAD
# ---------------------------------------------------------------------------

proc cbLpad(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 3: retNull(ctx); return
  let s = getStr(argv[0]); let n = int(getInt(argv[1])); let pad = getStr(argv[2])
  if pad == "" or n <= s.len: retStr(ctx, s[0 ..< min(n, s.len)]); return
  var r = ""
  while r.len + s.len < n: r.add(pad)
  retStr(ctx, r[r.len - (n - s.len) .. ^1] & s)

proc cbRpad(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 3: retNull(ctx); return
  let s = getStr(argv[0]); let n = int(getInt(argv[1])); let pad = getStr(argv[2])
  if pad == "" or n <= s.len: retStr(ctx, s[0 ..< min(n, s.len)]); return
  var r = s
  while r.len < n: r.add(pad)
  retStr(ctx, r[0 ..< n])

# ---------------------------------------------------------------------------
# MD5 / REPEAT / STRCMP
# ---------------------------------------------------------------------------

proc cbMd5(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retStr(ctx, getMD5(getStr(argv[0])))

proc cbRepeat(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  retStr(ctx, getStr(argv[0]).repeat(max(0, int(getInt(argv[1])))))

proc cbStrcmp(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let a = getStr(argv[0]); let b = getStr(argv[1])
  retInt(ctx, if a < b: -1 elif a > b: 1 else: 0)

# ---------------------------------------------------------------------------
# TIMESTAMPDIFF(unit, date1, date2)
# ---------------------------------------------------------------------------

proc cbTimestampdiff(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 3: retNull(ctx); return
  let unit = getStr(argv[0]).toUpperAscii()
  try:
    let layout = "yyyy-MM-dd HH:mm:ss"
    let d1 = parse(getStr(argv[1]), layout)
    let d2 = parse(getStr(argv[2]), layout)
    let dur = d2.toTime() - d1.toTime()
    case unit
    of "SECOND": retInt(ctx, dur.inSeconds())
    of "MINUTE": retInt(ctx, dur.inMinutes())
    of "HOUR":   retInt(ctx, dur.inHours())
    of "DAY":    retInt(ctx, dur.inDays())
    of "WEEK":   retInt(ctx, dur.inWeeks())
    of "MONTH":  retInt(ctx, int64(d2.month) - int64(d1.month) +
                              (int64(d2.year) - int64(d1.year)) * 12)
    of "YEAR":   retInt(ctx, int64(d2.year) - int64(d1.year))
    else: retNull(ctx)
  except: retNull(ctx)

proc parseTzArg(name: string): Timezone =
  ## Parse a MySQL timezone argument: "+HH:MM"/"-HH:MM" offset or IANA name.
  let n = name.strip()
  if n.len >= 3 and n[0] in {'+', '-'}:
    let sign = if n[0] == '+': 1 else: -1
    try:
      let parts = n[1 .. ^1].split(':')
      if parts.len == 2:
        return tzlib.staticTz(sign * parseInt(parts[0]),
                               sign * parseInt(parts[1]))
    except: discard
  # Named IANA timezone or abbreviation
  if n in ["UTC", "GMT", "Z"]: return utc()
  if n == "SYSTEM": return local()
  try:   return tzlib.tz(n)
  except: return utc()

proc cbConvertTz(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## CONVERT_TZ(dt, from_tz, to_tz) — convert datetime between timezones.
  if argc < 3: retNull(ctx); return
  let dtStr  = getStr(argv[0])
  let fromTz = getStr(argv[1])
  let toTz   = getStr(argv[2])
  try:
    let layout = if " " in dtStr: "yyyy-MM-dd HH:mm:ss" else: "yyyy-MM-dd"
    let dt        = parse(dtStr, layout, parseTzArg(fromTz))
    let converted = dt.inZone(parseTzArg(toTz))
    retStr(ctx, converted.format("yyyy-MM-dd HH:mm:ss"))
  except:
    retNull(ctx)

# MySQL metadata functions (no args)
proc cbVersion(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retStr(ctx, "8.0.32-mysqlite")

proc cbDatabase(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retStr(ctx, "mysqlite")

proc cbUser(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retStr(ctx, "root@localhost")

proc cbConnId(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retInt(ctx, 1)

proc cbRowCount(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retInt(ctx, 0)

proc cbLastInsertId(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retInt(ctx, 0)

# ---------------------------------------------------------------------------
# JSON helpers — path evaluator and containment check (uses std/json)
# ---------------------------------------------------------------------------

proc jsonExtractPath(node: JsonNode, path: string): JsonNode =
  ## Evaluate a MySQL/SQLite JSON path like $.key, $.arr[0], $.a.b
  if path == "$" or path == "": return node
  var cur = node
  var i = 1  # skip '$'
  while i < path.len and cur != nil:
    if path[i] == '.':
      inc i
      if i >= path.len: break
      var start = i
      while i < path.len and path[i] notin {'.', '[', ']'}: inc i
      let key = path[start ..< i]
      if cur.kind != JObject or key notin cur: return nil
      cur = cur[key]
    elif path[i] == '[':
      inc i
      let start = i
      while i < path.len and path[i] != ']': inc i
      try:
        let idx = parseInt(path[start ..< i])
        if cur.kind != JArray or idx < 0 or idx >= cur.len: return nil
        cur = cur[idx]
      except: return nil
      if i < path.len: inc i  # skip ']'
    else: inc i
  cur

proc jsonContainsImpl(target, candidate: JsonNode): bool =
  ## Recursive JSON containment as per MySQL semantics.
  if target == candidate: return true
  case target.kind
  of JArray:
    for item in target:
      if jsonContainsImpl(item, candidate): return true
    return false
  of JObject:
    if candidate.kind == JObject:
      for k, v in candidate:
        if k notin target: return false
        if not jsonContainsImpl(target[k], v): return false
      return true
    return false
  else: return false

proc jsonMergePatchImpl(target, patch: JsonNode): JsonNode =
  ## RFC 7396 merge patch.
  if patch.kind != JObject: return patch.copy()
  result = if target.kind == JObject: target.copy() else: newJObject()
  for k, v in patch:
    if v.kind == JNull: result.delete(k)
    elif k in result: result[k] = jsonMergePatchImpl(result[k], v)
    else: result[k] = v.copy()

# ---------------------------------------------------------------------------
# JSON_UNQUOTE(val) — strip JSON string quotes
# ---------------------------------------------------------------------------

proc cbJsonUnquote(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  let s = getStr(argv[0])
  try:
    let node = parseJson(s)
    case node.kind
    of JString: retStr(ctx, node.getStr())
    of JNull:   retNull(ctx)
    else:       retStr(ctx, $node)
  except:
    retStr(ctx, s)  # not valid JSON — return as-is

# ---------------------------------------------------------------------------
# JSON_CONTAINS(target, candidate [, path])
# ---------------------------------------------------------------------------

proc cbJsonContains(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## JSON_CONTAINS(target, candidate [, path])
  if argc < 2: retNull(ctx); return
  try:
    var targetNode = parseJson(getStr(argv[0]))
    let candNode   = parseJson(getStr(argv[1]))
    if argc >= 3:
      let path = getStr(argv[2])
      targetNode = jsonExtractPath(targetNode, path)
      if targetNode == nil: retInt(ctx, 0); return
    retInt(ctx, if jsonContainsImpl(targetNode, candNode): 1 else: 0)
  except: retInt(ctx, 0)

# ---------------------------------------------------------------------------
# JSON_CONTAINS_PATH(doc, one_or_all, path, ...) → 0/1
# ---------------------------------------------------------------------------

proc cbJsonContainsPath(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## JSON_CONTAINS_PATH(doc, 'one'|'all', path [, path ...])
  if argc < 3: retNull(ctx); return
  try:
    let node    = parseJson(getStr(argv[0]))
    let oneAll  = getStr(argv[1]).toLowerAscii()
    var found   = 0
    for pi in 2 ..< argc:
      let path = getStr(argv[pi])
      let r    = jsonExtractPath(node, path)
      if r != nil: inc found
    if oneAll == "all":
      retInt(ctx, if found == argc - 2: 1 else: 0)
    else:  # "one"
      retInt(ctx, if found > 0: 1 else: 0)
  except: retInt(ctx, 0)

# ---------------------------------------------------------------------------
# JSON_DEPTH(doc)
# ---------------------------------------------------------------------------

proc jsonDepthImpl(node: JsonNode): int =
  case node.kind
  of JObject:
    var maxChild = 0
    for _, v in node: maxChild = max(maxChild, jsonDepthImpl(v))
    result = 1 + maxChild
  of JArray:
    var maxChild = 0
    for v in node.elems: maxChild = max(maxChild, jsonDepthImpl(v))
    result = 1 + maxChild
  else: result = 1

proc cbJsonDepth(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  try:
    let node = parseJson(getStr(argv[0]))
    retInt(ctx, int64(jsonDepthImpl(node)))
  except: retNull(ctx)

# ---------------------------------------------------------------------------
# JSON_LENGTH(doc [, path]) — array length or object key count
# ---------------------------------------------------------------------------

proc cbJsonLength(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## JSON_LENGTH(doc [, path]) — array length or object key count
  if argc < 1: retNull(ctx); return
  try:
    var node = parseJson(getStr(argv[0]))
    if argc >= 2:
      let path = getStr(argv[1])
      node = jsonExtractPath(node, path)
      if node == nil: retNull(ctx); return
    case node.kind
    of JArray:  retInt(ctx, int64(node.len))
    of JObject: retInt(ctx, int64(node.len))
    else:       retInt(ctx, 1)
  except: retNull(ctx)

# ---------------------------------------------------------------------------
# JSON_MERGE_PATCH(doc1, doc2) — simplified: doc2 wins at top level
# ---------------------------------------------------------------------------

proc cbJsonMergePatch(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## JSON_MERGE_PATCH(doc1, doc2 [, ...]) — RFC 7396 merge patch
  if argc < 2: retNull(ctx); return
  try:
    var result2 = parseJson(getStr(argv[0]))
    for i in 1 ..< argc:
      let patch = parseJson(getStr(argv[i]))
      result2 = jsonMergePatchImpl(result2, patch)
    retStr(ctx, $result2)
  except: retNull(ctx)

# ---------------------------------------------------------------------------
# JSON_KEYS(doc) — return array of keys for a JSON object
# ---------------------------------------------------------------------------

proc cbJsonKeys(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## JSON_KEYS(doc [, path]) — return array of top-level keys
  if argc < 1: retNull(ctx); return
  try:
    var node = parseJson(getStr(argv[0]))
    if argc >= 2:
      let path = getStr(argv[1])
      node = jsonExtractPath(node, path)
      if node == nil: retNull(ctx); return
    if node.kind != JObject: retNull(ctx); return
    var arr = newJArray()
    for k, _ in node: arr.add(newJString(k))
    retStr(ctx, $arr)
  except: retNull(ctx)

# ---------------------------------------------------------------------------
# UUID() — random UUID v4
# ---------------------------------------------------------------------------

proc cbUUID(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  var b: array[16, uint8]
  for i in 0..15: b[i] = uint8(rand(255))
  b[6] = (b[6] and 0x0F) or 0x40   # version 4
  b[8] = (b[8] and 0x3F) or 0x80   # variant 10xx
  retStr(ctx, fmt"{b[0]:02x}{b[1]:02x}{b[2]:02x}{b[3]:02x}-" &
              fmt"{b[4]:02x}{b[5]:02x}-{b[6]:02x}{b[7]:02x}-" &
              fmt"{b[8]:02x}{b[9]:02x}-" &
              fmt"{b[10]:02x}{b[11]:02x}{b[12]:02x}{b[13]:02x}{b[14]:02x}{b[15]:02x}")

# ---------------------------------------------------------------------------
# SLEEP(n) — no-op, return 0
# ---------------------------------------------------------------------------

proc cbSleep(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retInt(ctx, 0)

# ---------------------------------------------------------------------------
# RAND([seed]) — float 0.0–1.0
# ---------------------------------------------------------------------------

proc cbRand(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc >= 1: randomize(getInt(argv[0]))
  retDbl(ctx, rand(1.0))

# ---------------------------------------------------------------------------
# ANY_VALUE(expr) — MySQL 5.7+ GROUP BY relaxation, return as-is
# ---------------------------------------------------------------------------

proc cbAnyValue(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  case sq3.value_type(argv[0])
  of sq3.SQLITE_INTEGER: retInt(ctx, getInt(argv[0]))
  of sq3.SQLITE_FLOAT:   retDbl(ctx, sq3.value_double(argv[0]))
  of sq3.SQLITE_NULL:    retNull(ctx)
  else:                  retStr(ctx, getStr(argv[0]))

# ---------------------------------------------------------------------------
# String functions
# ---------------------------------------------------------------------------

proc cbConcat(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  var r = ""
  for i in 0 ..< argc: r.add(getStr(argv[i]))
  retStr(ctx, r)

proc cbConcatWs(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  let sep = getStr(argv[0])
  var parts: seq[string]
  for i in 1 ..< argc: parts.add(getStr(argv[i]))
  retStr(ctx, parts.join(sep))

proc cbLeft(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let s = getStr(argv[0]); let n = max(0, int(getInt(argv[1])))
  retStr(ctx, s[0 ..< min(n, s.len)])

proc cbRight(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let s = getStr(argv[0]); let n = max(0, int(getInt(argv[1])))
  retStr(ctx, s[max(0, s.len - n) .. ^1])

proc cbCharLength(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retInt(ctx, int64(getStr(argv[0]).len))

proc cbLocate(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## LOCATE(substr, str [, pos]) — 1-based, 0 if not found
  if argc < 2: retNull(ctx); return
  let sub  = getStr(argv[0]).toLowerAscii()
  let s    = getStr(argv[1]).toLowerAscii()
  let startAt = if argc >= 3: max(0, int(getInt(argv[2])) - 1) else: 0
  let idx     = s.find(sub, startAt)
  retInt(ctx, if idx >= 0: int64(idx + 1) else: 0)

proc cbReverse(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  var r = getStr(argv[0])
  for i in 0 ..< r.len div 2:
    swap(r[i], r[r.len - 1 - i])
  retStr(ctx, r)

proc cbSpace(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retStr(ctx, " ".repeat(max(0, int(getInt(argv[0])))))

proc cbFormat(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## FORMAT(number, decimals) — returns formatted string with commas
  if argc < 2: retNull(ctx); return
  let x = sq3.value_double(argv[0])
  let d = max(0, int(getInt(argv[1])))
  let rounded = formatFloat(x, ffDecimal, d)
  # Add thousands separator
  let parts = rounded.split('.')
  var intPart = parts[0]
  let neg = intPart.startsWith("-")
  if neg: intPart = intPart[1..^1]
  var withCommas = ""
  for i, ch in intPart:
    if i > 0 and (intPart.len - i) mod 3 == 0: withCommas.add(',')
    withCommas.add(ch)
  let result2 = (if neg: "-" else: "") & withCommas &
                (if d > 0: "." & (if parts.len > 1: parts[1] else: "0".repeat(d)) else: "")
  retStr(ctx, result2)

# ---------------------------------------------------------------------------
# Date/time extraction functions
# ---------------------------------------------------------------------------

proc cbYear(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  let s = getStr(argv[0])
  if s.len >= 4:
    try: retInt(ctx, parseInt(s[0..3])) except: retNull(ctx)
  else: retNull(ctx)

proc cbMonth(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  let s = getStr(argv[0])
  if s.len >= 7:
    try: retInt(ctx, parseInt(s[5..6])) except: retNull(ctx)
  else: retNull(ctx)

proc cbDay(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  let s = getStr(argv[0])
  if s.len >= 10:
    try: retInt(ctx, parseInt(s[8..9])) except: retNull(ctx)
  else: retNull(ctx)

proc cbHour(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  let s = getStr(argv[0])
  let t = if " " in s: s.split(" ")[1] else: s
  if t.len >= 2:
    try: retInt(ctx, parseInt(t[0..1])) except: retNull(ctx)
  else: retNull(ctx)

proc cbMinute(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  let s = getStr(argv[0])
  let t = if " " in s: s.split(" ")[1] else: s
  if t.len >= 5:
    try: retInt(ctx, parseInt(t[3..4])) except: retNull(ctx)
  else: retNull(ctx)

proc cbSecond(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  let s = getStr(argv[0])
  let t = if " " in s: s.split(" ")[1] else: s
  if t.len >= 8:
    try: retInt(ctx, parseInt(t[6..7])) except: retNull(ctx)
  else: retNull(ctx)

proc cbDatePart(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## DATE(datetime) — extract date part
  let s = getStr(argv[0])
  let spaceAt = s.find(' ')
  retStr(ctx, if spaceAt >= 0: s[0 ..< spaceAt] else: s)

proc cbTimePart(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## TIME(datetime) — extract time part
  let s = getStr(argv[0])
  let spaceAt = s.find(' ')
  retStr(ctx, if spaceAt >= 0: s[spaceAt + 1 .. ^1] else: s)

proc cbWeek(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## WEEK(date [, mode]) — simplified: ISO week number
  let s = getStr(argv[0])
  try:
    let dt = parse(s[0..9], "yyyy-MM-dd")
    retInt(ctx, int64(dt.yearday div 7))
  except: retNull(ctx)

proc cbQuarter(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  let s = getStr(argv[0])
  if s.len >= 7:
    try:
      let m = parseInt(s[5..6])
      retInt(ctx, int64((m - 1) div 3 + 1))
    except: retNull(ctx)
  else: retNull(ctx)

proc cbDayOfWeek(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## DAYOFWEEK: 1=Sunday ... 7=Saturday
  try:
    let dt = parse(getStr(argv[0])[0..9], "yyyy-MM-dd")
    retInt(ctx, int64(dt.weekday.ord + 2) mod 7 + 1)
  except: retNull(ctx)

proc cbDayOfYear(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  try:
    let dt = parse(getStr(argv[0])[0..9], "yyyy-MM-dd")
    retInt(ctx, int64(dt.yearday))
  except: retNull(ctx)

# ---------------------------------------------------------------------------
# Math extras
# ---------------------------------------------------------------------------

proc cbTruncateMath(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## TRUNCATE(x, d) — truncate to d decimal places (not TRUNCATE TABLE)
  if argc < 2: retNull(ctx); return
  let x = sq3.value_double(argv[0])
  let d = int(getInt(argv[1]))
  let factor = pow(10.0, float(d))
  retDbl(ctx, trunc(x * factor) / factor)

# ---------------------------------------------------------------------------
# GET_LOCK / RELEASE_LOCK / IS_FREE_LOCK / IS_USED_LOCK — advisory lock stubs
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Math extras: MOD, SIGN, LOG2, DEGREES, RADIANS
# ---------------------------------------------------------------------------

proc cbMod(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let b = getInt(argv[1])
  if b == 0: retNull(ctx); return
  retInt(ctx, getInt(argv[0]) mod b)

proc cbSign(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  let v = sq3.value_double(argv[0])
  retInt(ctx, if v > 0: 1 elif v < 0: -1 else: 0)

proc cbLog2(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  let v = sq3.value_double(argv[0])
  if v <= 0: retNull(ctx); return
  retDbl(ctx, log2(v))

proc cbDegrees(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retDbl(ctx, sq3.value_double(argv[0]) * 180.0 / PI)

proc cbRadians(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retDbl(ctx, sq3.value_double(argv[0]) * PI / 180.0)

# ---------------------------------------------------------------------------
# Date extras: TO_DAYS, FROM_DAYS, PERIOD_ADD, PERIOD_DIFF, MICROSECOND
# ---------------------------------------------------------------------------

proc cbToDays(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## TO_DAYS(date) — days since year 0 (MySQL epoch)
  if argc < 1: retNull(ctx); return
  let s = getStr(argv[0])
  try:
    let dt   = parse(s[0 .. min(9, s.len-1)], "yyyy-MM-dd")
    let base = dateTime(1, mJan, 1)
    retInt(ctx, int64((dt.toTime() - base.toTime()).inDays()) + 366)
  except: retNull(ctx)

proc cbFromDays(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## FROM_DAYS(n) — date from days since year 0
  if argc < 1: retNull(ctx); return
  let n = getInt(argv[0]) - 366
  try:
    let base = dateTime(1, mJan, 1)
    let dt   = base + initDuration(days = n)
    retStr(ctx, dt.format("yyyy-MM-dd"))
  except: retNull(ctx)

proc cbPeriodAdd(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## PERIOD_ADD(P, N) — add N months to period YYMM or YYYYMM, return YYYYMM
  if argc < 2: retNull(ctx); return
  try:
    var p = int(getInt(argv[0]))
    let n = int(getInt(argv[1]))
    let yr  = if p > 9999: p div 100 else: (if p div 100 < 70: 2000 + p div 100 else: 1900 + p div 100)
    let mo  = p mod 100
    let total = yr * 12 + (mo - 1) + n
    retInt(ctx, int64((total div 12) * 100 + (total mod 12) + 1))
  except: retNull(ctx)

proc cbPeriodDiff(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## PERIOD_DIFF(P1, P2) — months between two YYYYMM periods
  if argc < 2: retNull(ctx); return
  proc toMonths(p: int): int =
    let yr = if p > 9999: p div 100 else: (if p div 100 < 70: 2000 + p div 100 else: 1900 + p div 100)
    yr * 12 + (p mod 100)
  retInt(ctx, int64(toMonths(int(getInt(argv[0]))) - toMonths(int(getInt(argv[1])))))

proc cbMicrosecond(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retInt(ctx, 0)   # SQLite datetime has no sub-second precision

# ---------------------------------------------------------------------------
# String extras: ELT, CHAR, BIN, OCT, CONV
# ---------------------------------------------------------------------------

proc cbElt(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## ELT(n, s1, s2, ...) — return n-th string (1-based)
  if argc < 2: retNull(ctx); return
  let n = int(getInt(argv[0]))
  if n < 1 or n >= argc: retNull(ctx); return
  retStr(ctx, getStr(argv[n]))

proc cbCharFn(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## CHAR(n, ...) — character(s) from ASCII codes
  var r = ""
  for i in 0 ..< argc:
    let c = int(getInt(argv[i])) and 0xFF
    r.add(chr(c))
  retStr(ctx, r)

proc cbBin(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retStr(ctx, toBin(getInt(argv[0]), 1))

proc cbOct(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retStr(ctx, toOct(getInt(argv[0]), 1))

proc cbConv(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## CONV(n, from_base, to_base)
  if argc < 3: retNull(ctx); return
  let s    = getStr(argv[0]).strip()
  let fb   = int(getInt(argv[1]))
  let tb   = int(getInt(argv[2]))
  if fb < 2 or fb > 36 or tb < 2 or tb > 36: retNull(ctx); return
  try:
    var n: int64 = 0
    for ch in s:
      let d = if ch in '0'..'9': ord(ch) - ord('0')
              elif ch in 'a'..'z': ord(ch) - ord('a') + 10
              elif ch in 'A'..'Z': ord(ch) - ord('A') + 10
              else: break
      if d >= fb: break
      n = n * int64(fb) + int64(d)
    if tb == 10: retStr(ctx, $n); return
    var r = ""
    var v = n
    while v > 0:
      let d = int(v mod int64(tb))
      r = (if d < 10: $chr(ord('0') + d) else: $chr(ord('a') + d - 10)) & r
      v = v div int64(tb)
    retStr(ctx, if r.len == 0: "0" else: r)
  except: retNull(ctx)

# ---------------------------------------------------------------------------
# Network / Crypto stubs: INET_ATON, INET_NTOA, SHA1, SHA2
# ---------------------------------------------------------------------------

proc cbInetAton(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  let parts = getStr(argv[0]).split('.')
  if parts.len != 4: retNull(ctx); return
  try:
    let n = (parseInt(parts[0]) shl 24) or (parseInt(parts[1]) shl 16) or
            (parseInt(parts[2]) shl 8)  or  parseInt(parts[3])
    retInt(ctx, int64(n))
  except: retNull(ctx)

proc cbInetNtoa(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  let n = getInt(argv[0])
  retStr(ctx, fmt"{(n shr 24) and 0xFF}.{(n shr 16) and 0xFF}.{(n shr 8) and 0xFF}.{n and 0xFF}")

proc cbSha1(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retStr(ctx, toLowerAscii($sha1lib.secureHash(getStr(argv[0]))))

proc cbSha2(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## SHA2(str, bits) — proper SHA-224/256/384/512 via checksums package.
  if argc < 2: retNull(ctx); return
  let s    = getStr(argv[0])
  let bits = getInt(argv[1])
  case bits
  of 224:     retStr(ctx, $sha2lib.secureHash(sha2lib.Sha_224, s))
  of 0, 256:  retStr(ctx, $sha2lib.secureHash(sha2lib.Sha_256, s))
  of 384:     retStr(ctx, $sha2lib.secureHash(sha2lib.Sha_384, s))
  of 512:     retStr(ctx, $sha2lib.secureHash(sha2lib.Sha_512, s))
  else:       retNull(ctx)

# ---------------------------------------------------------------------------
# ISNULL(x) — returns 1 if x IS NULL, else 0
# ---------------------------------------------------------------------------

proc cbIsNull(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retInt(ctx, if sq3.value_type(argv[0]) == sq3.SQLITE_NULL: 1 else: 0)

# ---------------------------------------------------------------------------
# TIMESTAMPADD(unit, n, datetime)
# ---------------------------------------------------------------------------

proc cbTimestampadd(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 3: retNull(ctx); return
  let unit  = getStr(argv[0]).toUpperAscii()
  let n     = getInt(argv[1])
  let dtStr = getStr(argv[2])
  try:
    let layout = if " " in dtStr: "yyyy-MM-dd HH:mm:ss" else: "yyyy-MM-dd"
    let dt = parse(dtStr, layout)
    let newDt =
      case unit
      of "SECOND","SQL_TSI_SECOND": dt + initDuration(seconds = n)
      of "MINUTE","SQL_TSI_MINUTE": dt + initDuration(minutes = n)
      of "HOUR","SQL_TSI_HOUR":     dt + initDuration(hours   = n)
      of "DAY","SQL_TSI_DAY":       dt + initDuration(days    = n)
      of "WEEK","SQL_TSI_WEEK":     dt + initDuration(weeks   = n)
      of "MONTH","SQL_TSI_MONTH":
        let mo0      = dt.month.ord + int(n)
        let yearDelta = if mo0 >= 0: mo0 div 12 else: (mo0 - 11) div 12
        let newMo    = Month(((mo0 mod 12) + 12) mod 12)
        let newYr    = dt.year + yearDelta
        try: dateTime(newYr, newMo, dt.monthday, dt.hour, dt.minute, dt.second)
        except: dateTime(newYr, newMo, 28, dt.hour, dt.minute, dt.second)
      of "QUARTER","SQL_TSI_QUARTER":
        let mo0      = dt.month.ord + int(n) * 3
        let yearDelta = if mo0 >= 0: mo0 div 12 else: (mo0 - 11) div 12
        let newMo    = Month(((mo0 mod 12) + 12) mod 12)
        let newYr    = dt.year + yearDelta
        try: dateTime(newYr, newMo, dt.monthday, dt.hour, dt.minute, dt.second)
        except: dateTime(newYr, newMo, 28, dt.hour, dt.minute, dt.second)
      of "YEAR","SQL_TSI_YEAR":
        try: dateTime(dt.year + int(n), dt.month, dt.monthday, dt.hour, dt.minute, dt.second)
        except: dateTime(dt.year + int(n), dt.month, 28, dt.hour, dt.minute, dt.second)
      else: dt
    let outFmt = if " " in dtStr: "yyyy-MM-dd HH:mm:ss" else: "yyyy-MM-dd"
    retStr(ctx, newDt.format(outFmt))
  except:
    retNull(ctx)

# ---------------------------------------------------------------------------
# WEIGHT_STRING(str) — stub, returns NULL (MySQL internal, used by some tools)
# ---------------------------------------------------------------------------

proc cbWeightString(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retNull(ctx)

# ---------------------------------------------------------------------------
# REGEXP_LIKE(str, pattern [, flags]) — uses std/re (system PCRE)
# ---------------------------------------------------------------------------

proc cbRegexpLike(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let s       = getStr(argv[0])
  let pattern = getStr(argv[1])
  let flags   = if argc >= 3: getStr(argv[2]).toLowerAscii() else: ""
  try:
    let compiled = if "i" in flags or "c" notin flags:
                     re.re("(?i)" & pattern)
                   else:
                     re.re(pattern)
    retInt(ctx, if s.find(compiled) >= 0: 1 else: 0)
  except:
    retInt(ctx, 0)

# ---------------------------------------------------------------------------
# REGEXP operator support — SQLite calls regexp(pattern, str) for x REGEXP y
# ---------------------------------------------------------------------------

proc cbRegexp(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  ## SQLite's REGEXP operator: `x REGEXP y` → `regexp(y, x)` (pattern, str).
  ## MySQL REGEXP is case-insensitive by default.
  if argc < 2: retNull(ctx); return
  let pattern = getStr(argv[0])
  let s       = getStr(argv[1])
  try:
    let compiled = re.re("(?i)" & pattern)
    retInt(ctx, if s.find(compiled) >= 0: 1 else: 0)
  except:
    retInt(ctx, 0)

# ---------------------------------------------------------------------------
# STDDEV / VARIANCE aggregates — Welford's online algorithm
# ---------------------------------------------------------------------------

type AggWelford {.pure.} = object
  count: int64
  mean:  float64
  m2:    float64

proc stepWelford(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if sq3.value_type(argv[0]) == sq3.SQLITE_NULL: return
  let agg = cast[ptr AggWelford](sq3.aggregate_context(ctx, sizeof(AggWelford).cint))
  if agg == nil: return
  let x      = sq3.value_double(argv[0])
  agg.count += 1
  let delta  = x - agg.mean
  agg.mean  += delta / float64(agg.count)
  let delta2 = x - agg.mean
  agg.m2    += delta * delta2

proc finalVarPop(ctx: Ctx) {.cdecl.} =
  let agg = cast[ptr AggWelford](sq3.aggregate_context(ctx, 0))
  if agg == nil or agg.count < 1: retNull(ctx); return
  retDbl(ctx, agg.m2 / float64(agg.count))

proc finalVarSamp(ctx: Ctx) {.cdecl.} =
  let agg = cast[ptr AggWelford](sq3.aggregate_context(ctx, 0))
  if agg == nil or agg.count < 2: retNull(ctx); return
  retDbl(ctx, agg.m2 / float64(agg.count - 1))

proc finalStddevPop(ctx: Ctx) {.cdecl.} =
  let agg = cast[ptr AggWelford](sq3.aggregate_context(ctx, 0))
  if agg == nil or agg.count < 1: retNull(ctx); return
  retDbl(ctx, sqrt(agg.m2 / float64(agg.count)))

proc finalStddevSamp(ctx: Ctx) {.cdecl.} =
  let agg = cast[ptr AggWelford](sq3.aggregate_context(ctx, 0))
  if agg == nil or agg.count < 2: retNull(ctx); return
  retDbl(ctx, sqrt(agg.m2 / float64(agg.count - 1)))

# ---------------------------------------------------------------------------
# GREATEST / LEAST — variadic, NULL-propagating
# ---------------------------------------------------------------------------

proc cbGreatest(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  for i in 0 ..< argc:
    if sq3.value_type(argv[i]) == sq3.SQLITE_NULL: retNull(ctx); return
  var best = 0
  for i in 1 ..< argc:
    case sq3.value_type(argv[best])
    of sq3.SQLITE_INTEGER, sq3.SQLITE_FLOAT:
      if sq3.value_double(argv[i]) > sq3.value_double(argv[best]): best = i
    else:
      if getStr(argv[i]) > getStr(argv[best]): best = i
  case sq3.value_type(argv[best])
  of sq3.SQLITE_INTEGER: retInt(ctx, getInt(argv[best]))
  of sq3.SQLITE_FLOAT:   retDbl(ctx, sq3.value_double(argv[best]))
  else:                  retStr(ctx, getStr(argv[best]))

proc cbLeast(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  for i in 0 ..< argc:
    if sq3.value_type(argv[i]) == sq3.SQLITE_NULL: retNull(ctx); return
  var best = 0
  for i in 1 ..< argc:
    case sq3.value_type(argv[best])
    of sq3.SQLITE_INTEGER, sq3.SQLITE_FLOAT:
      if sq3.value_double(argv[i]) < sq3.value_double(argv[best]): best = i
    else:
      if getStr(argv[i]) < getStr(argv[best]): best = i
  case sq3.value_type(argv[best])
  of sq3.SQLITE_INTEGER: retInt(ctx, getInt(argv[best]))
  of sq3.SQLITE_FLOAT:   retDbl(ctx, sq3.value_double(argv[best]))
  else:                  retStr(ctx, getStr(argv[best]))

proc cbGetLock(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retInt(ctx, 1)   # always succeeds (single-process, no real locking needed)

proc cbReleaseLock(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retInt(ctx, 1)   # 1 = lock was held and released

proc cbIsFreeLock(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retInt(ctx, 1)   # always free

proc cbIsUsedLock(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  retNull(ctx)     # NULL = not held by any connection

# ---------------------------------------------------------------------------
# STR_TO_DATE(str, format)
# ---------------------------------------------------------------------------

proc cbStrToDate(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let s   = getStr(argv[0])
  let fmt = getStr(argv[1])
  let nimFmt = mysqlFmtToNim(fmt)
  try:
    let dt = parse(s, nimFmt)
    let hasTime = "%H" in fmt or "%h" in fmt or "%I" in fmt or
                  "%T" in fmt or "%r" in fmt or "%i" in fmt or
                  "%S" in fmt or "%s" in fmt
    if hasTime:
      retStr(ctx, dt.format("yyyy-MM-dd HH:mm:ss"))
    else:
      retStr(ctx, dt.format("yyyy-MM-dd"))
  except:
    retNull(ctx)

# ---------------------------------------------------------------------------
# LAST_DAY(date) — last day of the month
# ---------------------------------------------------------------------------

proc cbLastDay(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  let s = getStr(argv[0])
  try:
    let dt = parse(s[0 .. min(9, s.len-1)], "yyyy-MM-dd")
    let nextMonth =
      if dt.month == mDec: dateTime(dt.year + 1, mJan, 1)
      else: dateTime(dt.year, Month(dt.month.ord + 1), 1)
    let lastDay = nextMonth - initDuration(days = 1)
    retStr(ctx, lastDay.format("yyyy-MM-dd"))
  except:
    retNull(ctx)

# ---------------------------------------------------------------------------
# MAKEDATE(year, dayofyear) / MAKETIME(h, m, s)
# ---------------------------------------------------------------------------

proc cbMakedate(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let year = int(getInt(argv[0]))
  let doy  = int(getInt(argv[1]))
  if doy <= 0: retNull(ctx); return
  try:
    let base = dateTime(year, mJan, 1)
    let dt   = base + initDuration(days = doy - 1)
    retStr(ctx, dt.format("yyyy-MM-dd"))
  except:
    retNull(ctx)

proc cbMaketime(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 3: retNull(ctx); return
  let h = int(getInt(argv[0]))
  let m = int(getInt(argv[1]))
  let s = int(getInt(argv[2]))
  retStr(ctx, fmt"{h:02}:{m:02}:{s:02}")

# ---------------------------------------------------------------------------
# TIME_TO_SEC / SEC_TO_TIME / TIMEDIFF / ADDTIME
# ---------------------------------------------------------------------------

proc timeToSecs(t: string): int64 =
  let parts = t.split(':')
  if parts.len < 2: return 0
  try:
    let h = parseInt(parts[0])
    let m = parseInt(parts[1])
    let s = if parts.len > 2: parseInt(parts[2]) else: 0
    return int64(h * 3600 + m * 60 + s)
  except: return 0

proc secsToTimeStr(secs: int64): string =
  let neg  = secs < 0
  let abs  = if neg: -secs else: secs
  let h    = abs div 3600
  let m    = (abs mod 3600) div 60
  let s    = abs mod 60
  let r    = fmt"{h:02}:{m:02}:{s:02}"
  if neg: "-" & r else: r

proc cbTimeToSec(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retInt(ctx, timeToSecs(getStr(argv[0])))

proc cbSecToTime(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 1: retNull(ctx); return
  retStr(ctx, secsToTimeStr(getInt(argv[0])))

proc cbTimediff(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let s1 = getStr(argv[0])
  let s2 = getStr(argv[1])
  # Extract time component from datetime if needed
  let t1 = if " " in s1: s1.split(" ")[1] else: s1
  let t2 = if " " in s2: s2.split(" ")[1] else: s2
  retStr(ctx, secsToTimeStr(timeToSecs(t1) - timeToSecs(t2)))

proc cbAddtime(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if argc < 2: retNull(ctx); return
  let base = getStr(argv[0])
  let tstr = getStr(argv[1])
  let neg  = tstr.startsWith("-")
  let t    = if neg: tstr[1 .. ^1] else: tstr
  let secs = timeToSecs(t) * (if neg: -1'i64 else: 1'i64)
  try:
    if " " in base:
      let dt    = parse(base, "yyyy-MM-dd HH:mm:ss")
      let newDt = dt + initDuration(seconds = secs)
      retStr(ctx, newDt.format("yyyy-MM-dd HH:mm:ss"))
    else:
      retStr(ctx, secsToTimeStr(timeToSecs(base) + secs))
  except:
    retNull(ctx)

# ---------------------------------------------------------------------------
# BIT_AND / BIT_OR / BIT_XOR — aggregate functions
# ---------------------------------------------------------------------------

type AggBits {.pure.} = object
  val:  int64
  init: int32   ## 0 = no rows seen yet

proc stepBitAnd(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if sq3.value_type(argv[0]) == sq3.SQLITE_NULL: return
  let agg = cast[ptr AggBits](sq3.aggregate_context(ctx, sizeof(AggBits).cint))
  if agg == nil: return
  if agg.init == 0: agg.val = -1'i64; agg.init = 1
  agg.val = agg.val and getInt(argv[0])

proc finalBitAnd(ctx: Ctx) {.cdecl.} =
  let agg = cast[ptr AggBits](sq3.aggregate_context(ctx, 0))
  retInt(ctx, if agg != nil and agg.init != 0: agg.val else: -1'i64)

proc stepBitOr(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if sq3.value_type(argv[0]) == sq3.SQLITE_NULL: return
  let agg = cast[ptr AggBits](sq3.aggregate_context(ctx, sizeof(AggBits).cint))
  if agg == nil: return
  agg.val = agg.val or getInt(argv[0])

proc finalBitOr(ctx: Ctx) {.cdecl.} =
  let agg = cast[ptr AggBits](sq3.aggregate_context(ctx, 0))
  retInt(ctx, if agg != nil: agg.val else: 0)

proc stepBitXor(ctx: Ctx, argc: int32, argv: Args) {.cdecl.} =
  if sq3.value_type(argv[0]) == sq3.SQLITE_NULL: return
  let agg = cast[ptr AggBits](sq3.aggregate_context(ctx, sizeof(AggBits).cint))
  if agg == nil: return
  agg.val = agg.val xor getInt(argv[0])

proc finalBitXor(ctx: Ctx) {.cdecl.} =
  let agg = cast[ptr AggBits](sq3.aggregate_context(ctx, 0))
  retInt(ctx, if agg != nil: agg.val else: 0)

# ---------------------------------------------------------------------------
# Registration
# ---------------------------------------------------------------------------

type RegEntry = tuple[name: string, nArg: int32, cb: sq3.Create_function_func_func]

proc registerAll*(db: DbConn) =
  let entries: seq[RegEntry] = @[
    ("DATE_FORMAT",      2,  cbDateFormat),
    ("SUBSTRING_INDEX",  3,  cbSubstringIndex),
    ("FIND_IN_SET",      2,  cbFindInSet),
    ("FIELD",           -1,  cbField),
    ("FROM_UNIXTIME",   -1,  cbFromUnixtime),
    ("UNIX_TIMESTAMP",  -1,  cbUnixTimestamp),
    ("DATEDIFF",         2,  cbDatediff),
    ("LPAD",             3,  cbLpad),
    ("RPAD",             3,  cbRpad),
    ("MD5",              1,  cbMd5),
    ("REPEAT",           2,  cbRepeat),
    ("STRCMP",           2,  cbStrcmp),
    ("TIMESTAMPDIFF",    3,  cbTimestampdiff),
    ("CONVERT_TZ",       3,  cbConvertTz),
    ("VERSION",          0,  cbVersion),
    ("DATABASE",         0,  cbDatabase),
    ("SCHEMA",           0,  cbDatabase),
    ("USER",             0,  cbUser),
    ("CURRENT_USER",     0,  cbUser),
    ("CONNECTION_ID",    0,  cbConnId),
    ("ROW_COUNT",        0,  cbRowCount),
    ("LAST_INSERT_ID",   0,  cbLastInsertId),
    ("JSON_UNQUOTE",     1,  cbJsonUnquote),
    ("JSON_CONTAINS",   -1,  cbJsonContains),
    ("JSON_CONTAINS_PATH", -1, cbJsonContainsPath),
    ("JSON_DEPTH",       1,  cbJsonDepth),
    ("JSON_LENGTH",     -1,  cbJsonLength),
    ("JSON_MERGE_PATCH", 2,  cbJsonMergePatch),
    ("JSON_MERGE",       2,  cbJsonMergePatch),   # alias
    ("JSON_KEYS",       -1,  cbJsonKeys),
    # New functions
    ("UUID",             0,  cbUUID),
    ("UUID_SHORT",       0,  cbUUID),
    ("SLEEP",            1,  cbSleep),
    ("RAND",            -1,  cbRand),
    ("ANY_VALUE",        1,  cbAnyValue),
    ("CONCAT",          -1,  cbConcat),
    ("CONCAT_WS",       -1,  cbConcatWs),
    ("LEFT",             2,  cbLeft),
    ("RIGHT",            2,  cbRight),
    ("CHAR_LENGTH",      1,  cbCharLength),
    ("CHARACTER_LENGTH", 1,  cbCharLength),
    ("LOCATE",          -1,  cbLocate),
    ("POSITION",        -1,  cbLocate),
    ("REVERSE",          1,  cbReverse),
    ("SPACE",            1,  cbSpace),
    ("FORMAT",           2,  cbFormat),
    ("YEAR",             1,  cbYear),
    ("MONTH",            1,  cbMonth),
    ("DAY",              1,  cbDay),
    ("DAYOFMONTH",       1,  cbDay),
    ("HOUR",             1,  cbHour),
    ("MINUTE",           1,  cbMinute),
    ("SECOND",           1,  cbSecond),
    ("DATE",             1,  cbDatePart),
    ("TIME",             1,  cbTimePart),
    ("WEEK",            -1,  cbWeek),
    ("WEEKOFYEAR",       1,  cbWeek),
    ("QUARTER",          1,  cbQuarter),
    ("DAYOFWEEK",        1,  cbDayOfWeek),
    ("DAYOFYEAR",        1,  cbDayOfYear),
    ("TRUNCATE",         2,  cbTruncateMath),
    ("GREATEST",         -1,  cbGreatest),
    ("LEAST",            -1,  cbLeast),
    # Lock stubs
    ("GET_LOCK",          2,  cbGetLock),
    ("RELEASE_LOCK",      1,  cbReleaseLock),
    ("IS_FREE_LOCK",      1,  cbIsFreeLock),
    ("IS_USED_LOCK",      1,  cbIsUsedLock),
    # Date parsing / construction
    ("STR_TO_DATE",       2,  cbStrToDate),
    ("LAST_DAY",          1,  cbLastDay),
    ("MAKEDATE",          2,  cbMakedate),
    ("MAKETIME",          3,  cbMaketime),
    ("TIME_TO_SEC",       1,  cbTimeToSec),
    ("SEC_TO_TIME",       1,  cbSecToTime),
    ("TIMEDIFF",          2,  cbTimediff),
    ("ADDTIME",           2,  cbAddtime),
    # Math extras
    ("MOD",               2,  cbMod),
    ("SIGN",              1,  cbSign),
    ("LOG2",              1,  cbLog2),
    ("DEGREES",           1,  cbDegrees),
    ("RADIANS",           1,  cbRadians),
    # Date extras
    ("TO_DAYS",           1,  cbToDays),
    ("FROM_DAYS",         1,  cbFromDays),
    ("PERIOD_ADD",        2,  cbPeriodAdd),
    ("PERIOD_DIFF",       2,  cbPeriodDiff),
    ("MICROSECOND",       1,  cbMicrosecond),
    # String extras
    ("ELT",              -1,  cbElt),
    ("CHAR",             -1,  cbCharFn),
    ("BIN",               1,  cbBin),
    ("OCT",               1,  cbOct),
    ("CONV",              3,  cbConv),
    # Network / crypto
    ("INET_ATON",         1,  cbInetAton),
    ("INET_NTOA",         1,  cbInetNtoa),
    ("SHA1",              1,  cbSha1),
    ("SHA",               1,  cbSha1),
    ("SHA2",              2,  cbSha2),
    ("ISNULL",            1,  cbIsNull),
    ("TIMESTAMPADD",      3,  cbTimestampadd),
    ("WEIGHT_STRING",    -1,  cbWeightString),
    ("REGEXP_LIKE",      -1,  cbRegexpLike),
    # REGEXP operator (SQLite calls regexp(pattern, str) for x REGEXP y)
    ("regexp",            2,  cbRegexp),
  ]
  for e in entries:
    discard sq3.create_function(db, e.name.cstring, e.nArg,
                                sq3.SQLITE_UTF8 or sq3.SQLITE_DETERMINISTIC,
                                nil, e.cb, nil, nil)

  # Aggregate functions (step + finalize, no scalar func)
  type AggEntry = tuple[name: string, nArg: int32,
                        step:  sq3.Create_function_step_func,
                        final: sq3.Create_function_final_func]
  let aggEntries: seq[AggEntry] = @[
    ("BIT_AND",      1, stepBitAnd,   finalBitAnd),
    ("BIT_OR",       1, stepBitOr,    finalBitOr),
    ("BIT_XOR",      1, stepBitXor,   finalBitXor),
    # STDDEV / VARIANCE (Welford's online algorithm)
    ("VAR_POP",      1, stepWelford,  finalVarPop),
    ("VAR_SAMP",     1, stepWelford,  finalVarSamp),
    ("VARIANCE",     1, stepWelford,  finalVarSamp),  # MySQL VARIANCE = VAR_SAMP
    ("STDDEV_POP",   1, stepWelford,  finalStddevPop),
    ("STDDEV_SAMP",  1, stepWelford,  finalStddevSamp),
    ("STDDEV",       1, stepWelford,  finalStddevPop), # MySQL STDDEV = STDDEV_POP
    ("STD",          1, stepWelford,  finalStddevPop),
  ]
  for e in aggEntries:
    discard sq3.create_function(db, e.name.cstring, e.nArg,
                                sq3.SQLITE_UTF8,
                                nil, nil, e.step, e.final)
