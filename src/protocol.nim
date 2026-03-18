## MySQL wire protocol — packet encoding/decoding utilities.
import std/[asyncnet, asyncdispatch, random]
import zippy

# Threshold: only compress payloads larger than this (MySQL default: 50 bytes)
const CompressThreshold* = 50

# ---------------------------------------------------------------------------
# Low-level I/O
# ---------------------------------------------------------------------------

proc readExact*(sock: AsyncSocket, n: int): Future[string] {.async.} =
  result = ""
  while result.len < n:
    let chunk = await sock.recv(n - result.len)
    if chunk.len == 0:
      raise newException(IOError, "Connection closed")
    result.add(chunk)

# ---------------------------------------------------------------------------
# Uncompressed packet I/O (used during handshake and when compression is off)
# ---------------------------------------------------------------------------

proc readPacket*(sock: AsyncSocket): Future[tuple[sq: uint8, data: string]] {.async.} =
  let hdr = await readExact(sock, 4)
  let length = int(uint8(hdr[0])) or (int(uint8(hdr[1])) shl 8) or
               (int(uint8(hdr[2])) shl 16)
  let sq = uint8(hdr[3])
  let data = if length > 0: await readExact(sock, length) else: ""
  return (sq, data)

proc writePacket*(sock: AsyncSocket, sq: uint8, data: string) {.async.} =
  let n = data.len
  var pkt = newString(4 + n)
  pkt[0] = char(n and 0xFF)
  pkt[1] = char((n shr 8) and 0xFF)
  pkt[2] = char((n shr 16) and 0xFF)
  pkt[3] = char(sq)
  if n > 0:
    for i in 0..<n: pkt[4 + i] = data[i]
  await sock.send(pkt)

# ---------------------------------------------------------------------------
# Compressed packet I/O
#
# Compressed packet header (7 bytes):
#   [0..2]  compressed_payload_length  (3 bytes LE)
#   [3]     compression_sequence_id    (1 byte)
#   [4..6]  uncompressed_payload_length (3 bytes LE; 0 = not compressed)
#
# The payload is one or more standard MySQL packets (4-byte header + body).
# ---------------------------------------------------------------------------

proc readPacketCompressed*(sock: AsyncSocket):
    Future[tuple[sq: uint8, data: string]] {.async.} =
  ## Read one compressed envelope, decompress, then extract the inner packet.
  let hdr = await readExact(sock, 7)
  let compLen   = int(uint8(hdr[0])) or (int(uint8(hdr[1])) shl 8) or
                  (int(uint8(hdr[2])) shl 16)
  # hdr[3] = compress seq (ignored here — we track our own sq)
  let uncompLen = int(uint8(hdr[4])) or (int(uint8(hdr[5])) shl 8) or
                  (int(uint8(hdr[6])) shl 16)
  let payload = if compLen > 0: await readExact(sock, compLen) else: ""

  # Decompress
  var inner: string
  if uncompLen == 0:
    inner = payload          # payload was sent uncompressed
  else:
    inner = uncompress(payload, dfDeflate)

  # inner is one complete standard MySQL packet (4-byte header + body)
  if inner.len < 4:
    raise newException(IOError, "Compressed inner packet too short")
  let pktLen = int(uint8(inner[0])) or (int(uint8(inner[1])) shl 8) or
               (int(uint8(inner[2])) shl 16)
  let sq   = uint8(inner[3])
  let data = if pktLen > 0 and inner.len >= 4 + pktLen: inner[4 ..< 4 + pktLen] else: ""
  return (sq, data)

proc writePacketCompressed*(sock: AsyncSocket, csq: uint8,
                            sq: uint8, data: string): Future[uint8] {.async.} =
  ## Wrap one standard MySQL packet in a compressed envelope and send it.
  ## Returns the next compression sequence id.
  # Build the inner standard packet
  let n = data.len
  var inner = newString(4 + n)
  inner[0] = char(n and 0xFF)
  inner[1] = char((n shr 8) and 0xFF)
  inner[2] = char((n shr 16) and 0xFF)
  inner[3] = char(sq)
  for i in 0 ..< n: inner[4 + i] = data[i]

  # Decide whether to compress
  var payload: string
  var uncompLen: int
  if inner.len >= CompressThreshold:
    payload   = compress(inner, BestSpeed, dfDeflate)
    uncompLen = inner.len
  else:
    payload   = inner        # send uncompressed
    uncompLen = 0

  let compLen = payload.len
  var pkt = newString(7 + compLen)
  pkt[0] = char(compLen   and 0xFF)
  pkt[1] = char((compLen  shr  8) and 0xFF)
  pkt[2] = char((compLen  shr 16) and 0xFF)
  pkt[3] = char(csq)
  pkt[4] = char(uncompLen   and 0xFF)
  pkt[5] = char((uncompLen  shr  8) and 0xFF)
  pkt[6] = char((uncompLen  shr 16) and 0xFF)
  for i in 0 ..< compLen: pkt[7 + i] = payload[i]
  await sock.send(pkt)
  return csq + 1

# ---------------------------------------------------------------------------
# Encoding helpers
# ---------------------------------------------------------------------------

proc le16*(n: int): string =
  result = newString(2)
  result[0] = char(n and 0xFF)
  result[1] = char((n shr 8) and 0xFF)

proc le32*(n: int): string =
  result = newString(4)
  result[0] = char(n and 0xFF)
  result[1] = char((n shr 8) and 0xFF)
  result[2] = char((n shr 16) and 0xFF)
  result[3] = char((n shr 24) and 0xFF)

proc lenEncInt*(n: int): string =
  if n < 251:
    result = newString(1)
    result[0] = char(n)
  elif n < 65536:
    result = newString(3)
    result[0] = '\xFC'
    result[1] = char(n and 0xFF)
    result[2] = char((n shr 8) and 0xFF)
  elif n < 16777216:
    result = newString(4)
    result[0] = '\xFD'
    result[1] = char(n and 0xFF)
    result[2] = char((n shr 8) and 0xFF)
    result[3] = char((n shr 16) and 0xFF)
  else:
    result = newString(9)
    result[0] = '\xFE'
    for i in 1..8: result[i] = char((n shr ((i - 1) * 8)) and 0xFF)

proc lenEncStr*(s: string): string = lenEncInt(s.len) & s

# ---------------------------------------------------------------------------
# Decoding helpers (for client auth packet)
# ---------------------------------------------------------------------------

proc readLenEncInt*(data: string, pos: var int): int64 =
  if pos >= data.len: return 0
  let first = uint8(data[pos])
  inc pos
  if first < 251: return int64(first)
  elif first == 0xFC:
    result = int64(uint8(data[pos])) or (int64(uint8(data[pos+1])) shl 8)
    inc pos, 2
  elif first == 0xFD:
    result = int64(uint8(data[pos])) or (int64(uint8(data[pos+1])) shl 8) or
             (int64(uint8(data[pos+2])) shl 16)
    inc pos, 3
  elif first == 0xFE:
    result = 0
    for i in 0..7: result = result or (int64(uint8(data[pos+i])) shl (i*8))
    inc pos, 8

proc readLenEncStr*(data: string, pos: var int): string =
  ## Read a length-encoded string and advance pos.
  if pos >= data.len: return ""
  let length = int(readLenEncInt(data, pos))
  if length <= 0 or pos + length > data.len: return ""
  result = data[pos ..< pos + length]
  inc pos, length

proc readNullStr*(data: string, pos: var int): string =
  result = ""
  while pos < data.len and data[pos] != '\x00':
    result.add(data[pos])
    inc pos
  if pos < data.len: inc pos  # skip null terminator

# ---------------------------------------------------------------------------
# Packet builders
# ---------------------------------------------------------------------------

proc buildHandshake*(connId: uint32): string =
  var auth = newString(20)
  for i in 0..<20: auth[i] = char(rand(254) + 1)

  result = "\x0A"                          # protocol v10
  result.add("8.0.32-mysqlite\x00")        # server version
  result.add(le32(int(connId)))            # connection id
  result.add(auth[0..7])                   # auth-plugin-data part 1
  result.add("\x00")                       # filler

  # Capabilities: LONG_PASSWORD | FOUND_ROWS | LONG_FLAG | CONNECT_WITH_DB |
  #               COMPRESS | PROTOCOL_41 | TRANSACTIONS | SECURE_CONNECTION
  let capsLow: uint16 = 0x0001 or 0x0002 or 0x0004 or 0x0008 or
                        0x0020 or 0x0200 or 0x2000 or 0x8000
  result.add(le16(int(capsLow)))
  result.add("\x2D")                       # charset: utf8mb4 (45)
  result.add(le16(0x0002))                 # status: SERVER_STATUS_AUTOCOMMIT

  # Upper caps: CLIENT_PLUGIN_AUTH = 0x00080000 → upper word = 0x0008
  result.add(le16(0x0008))
  result.add(char(21))                     # auth plugin data length
  result.add(newString(10))                # reserved
  result.add(auth[8..19])                  # auth-plugin-data part 2 (12 bytes)
  result.add("\x00")                       # filler
  result.add("mysql_native_password\x00")

proc parseClientAuth*(data: string): tuple[caps: uint32, user: string, db: string] =
  if data.len < 32: return
  result.caps = uint32(uint8(data[0])) or (uint32(uint8(data[1])) shl 8) or
                (uint32(uint8(data[2])) shl 16) or (uint32(uint8(data[3])) shl 24)
  var pos = 32  # skip caps(4) + maxPkt(4) + charset(1) + reserved(23)
  result.user = readNullStr(data, pos)
  let authLen = readLenEncInt(data, pos)
  inc pos, int(authLen)
  if (result.caps and 0x00000008u32) != 0 and pos < data.len:
    result.db = readNullStr(data, pos)

proc buildOK*(affected: int64 = 0, lastId: int64 = 0): string =
  result = "\x00"
  result.add(lenEncInt(int(affected)))
  result.add(lenEncInt(int(lastId)))
  result.add(le16(0x0002))   # SERVER_STATUS_AUTOCOMMIT
  result.add(le16(0))        # warnings

proc buildERR*(code: uint16, msg: string, sqlState: string = "HY000"): string =
  result = "\xFF"
  result.add(le16(int(code)))
  result.add("#")
  let st = if sqlState.len >= 5: sqlState[0..4] else: sqlState
  result.add(st)
  result.add(msg)

proc buildEOF*(): string =
  result = "\xFE"
  result.add(le16(0))       # warnings
  result.add(le16(0x0002))  # status

const
  # MySQL column types
  MYSQL_TYPE_LONG*    = 0x03u8
  MYSQL_TYPE_STRING*  = 0xFEu8
  MYSQL_TYPE_VARSTR*  = 0xFDu8
  MYSQL_TYPE_BLOB*    = 0xFCu8

proc buildColumnDef*(name: string, table: string = "",
                     typ: uint8 = MYSQL_TYPE_VARSTR,
                     flags: uint16 = 0): string =
  result = lenEncStr("def")    # catalog
  result.add(lenEncStr(""))    # schema
  result.add(lenEncStr(table)) # table
  result.add(lenEncStr(table)) # org_table
  result.add(lenEncStr(name))  # name
  result.add(lenEncStr(name))  # org_name
  result.add("\x0C")           # next_length = 12
  result.add(le16(0x21))       # charset: utf8mb4
  result.add(le32(256))        # column_length
  result.add(char(typ))        # type
  result.add(le16(int(flags))) # flags
  result.add("\x00")           # decimals
  result.add("\x00\x00")       # filler

proc sendResultSet*(sock: AsyncSocket, sq: var uint8,
                    cols: seq[tuple[name: string, typ: uint8]],
                    rows: seq[seq[string]]) {.async.} =
  await writePacket(sock, sq, lenEncInt(cols.len)); inc sq
  for col in cols:
    await writePacket(sock, sq, buildColumnDef(col.name, typ = col.typ)); inc sq
  await writePacket(sock, sq, buildEOF()); inc sq
  for row in rows:
    var pkt = ""
    for field in row:
      pkt.add(lenEncStr(field))
    await writePacket(sock, sq, pkt); inc sq
  await writePacket(sock, sq, buildEOF()); inc sq
