(* wal.sig

   A write-ahead log (WAL) modeled as a *pure value* -- no IO, no clock, no
   randomness, no FFI, no threads anywhere. A `Wal.t` is just the ordered list
   of live entry payloads; every operation returns a new value, exactly like a
   persistent data structure (cf. `sml-kv`). Persistence/recovery is expressed
   purely as the (de)serialization pair `encode`/`decode` over `string`s, so
   the caller decides when and how the bytes hit a real device.

   ---- on-disk framing ----------------------------------------------------

   `encode` produces a deterministic, self-describing byte stream packed into a
   `string` (one `char` = one byte). Each entry is written as a record:

       +----------------+------------------+----------------+
       | length (4 BE)  | payload (length) | crc32 (4 BE)   |
       +----------------+------------------+----------------+

     - `length` is the payload size in bytes as a 4-byte big-endian unsigned
       integer.
     - `payload` is the raw entry bytes.
     - `crc32` is the CRC-32 (IEEE 802.3 polynomial 0xEDB88320, reflected,
       init/xorout 0xFFFFFFFF) of the *payload bytes only*, as a 4-byte
       big-endian unsigned integer. An empty payload is the one exception: its
       checksum is that of its four zero length bytes (0x2144DF1C), because
       crc32 "" = 0 would make any run of NUL bytes, such as a zero-filled file
       tail, decode as empty entries.

   Older versions did store 0 there, so their empty entries are eight NUL bytes.
   Those are still read as empty entries when an intact record that is not all
   zeros comes after them. At the end of the input, or right before a damaged
   record, they cannot be told from zero fill and count as damage. The converse
   also holds: a zeroed gap in the middle of a file that starts and ends exactly
   on record boundaries and is a multiple of 8 bytes long reads as empty entries.

   Records are concatenated in log order with no header or trailer, so the
   encoding of a given logical log is byte-identical on every run, machine, and
   compiler (MLton and Poly/ML alike). `encode (decode s) = s` for any `s`
   produced by `encode`, and `decode (encode w)` recovers `w`'s entries.

   ---- error handling -----------------------------------------------------

   `decode` is strict. It raises `Corrupt` on any framing error:
     - a record header that claims more payload bytes than remain in the input
       (a *truncated tail* -- e.g. a write that was cut off mid-record), or
     - a missing/short 4-byte CRC trailer, or
     - a CRC that does not match the recomputed checksum of the payload.
   A truncated final record is therefore *rejected* (not silently dropped):
   `decode` raises rather than returning a partial log. `replay` shares this
   behavior.

   `recover` is the tolerant counterpart for restarting after a crash: it keeps
   the intact records before the damage and says where they end. *)

signature WAL =
sig
  (* A write-ahead log value: the ordered live entries plus nothing else. *)
  type t

  (* Raised by `decode`/`replay` on bad framing or a CRC mismatch. *)
  exception Corrupt of string

  (* Raised by `append` on a payload over 2^32 - 1 bytes, whose size does not
     fit the 4-byte length field. *)
  exception TooLarge

  (* Why `recover` stopped reading:
       Clean        - the input ended exactly at a record boundary
       ShortHeader  - fewer than 4 bytes left for the length field
       ShortPayload - the length field claims more bytes than remain
       ShortTrailer - fewer than 4 bytes left for the CRC field
       BadCrc       - the stored and computed checksums differ *)
  datatype stop = Clean | ShortHeader | ShortPayload | ShortTrailer | BadCrc

  (* The empty log. *)
  val empty : t

  (* CRC-32 (IEEE 802.3, reflected, poly 0xEDB88320, init/xorout 0xFFFFFFFF)
     of the bytes of a string. Exposed because it defines the framing's
     trailer and is handy for callers verifying records by hand. *)
  val crc32 : string -> Word32.word

  (* `append w payload` returns `w` with `payload` (raw bytes in a string)
     added as the newest entry. Raises `TooLarge` if it cannot be framed. *)
  val append : t -> string -> t

  (* All live entries, oldest first. *)
  val entries : t -> string list

  (* `checkpoint w n` compacts the log by dropping its oldest `n` entries
     (a clamp: `n <= 0` is a no-op, `n >=` the length yields `empty`). *)
  val checkpoint : t -> int -> t

  (* Serialize to the deterministic length-prefixed + CRC32 framing above. *)
  val encode : t -> string

  (* Inverse of `encode`. Raises `Corrupt` on any framing/CRC error,
     including a truncated final record. *)
  val decode : string -> t

  (* The longest prefix of intact records. `validBytes` is the offset where it
     ends, the length to truncate the file to before appending again. Never
     raises. A damaged length field in the middle of the log looks the same as
     a torn tail, so when `stop` is not `Clean` there may be readable records
     after `validBytes`; a file cut exactly at a record boundary is `Clean`. *)
  val recover : string -> { log : t, validBytes : int, stop : stop }

  (* `decode` then `entries`: the live payloads of an encoded log. *)
  val replay : string -> string list
end
