(* wal.sml

   Implementation of `WAL` as an opaque structure `Wal`. A log value is just
   the ordered list of live entry payloads -- there is no mutable state, no IO,
   no clock, no randomness, no FFI, and no threads. Every operation is a pure
   function returning a new value.

   Byte-level care for cross-compiler determinism:
     - All checksum arithmetic is done in `Word32` (exactly 32 bits) so MLton
       and Poly/ML agree regardless of the native `Word` width.
     - Bytes are read/written via `Char.chr`/`Char.ord` on a `string`, treating
       one `char` as one 8-bit byte (the Basis guarantees `Char.maxOrd = 255`
       on both compilers).
     - The CRC-32 lookup table is built once at structure-initialization time
       from the reflected IEEE polynomial 0xEDB88320; the result is a pure
       constant, identical on every run. *)

structure Wal :> WAL =
struct
  (* A log is its live entries, oldest first. *)
  type t = string list

  exception Corrupt of string
  exception TooLarge

  datatype stop = Clean | ShortHeader | ShortPayload | ShortTrailer | BadCrc

  val empty : t = []

  (* The largest payload the 4-byte length field can describe, 2^32 - 1. The
     comparison is in LargeInt because the limit does not fit MLton's `int`. *)
  val maxPayload : LargeInt.int = 4294967295

  fun append w payload =
    if LargeInt.fromInt (String.size payload) > maxPayload then raise TooLarge
    else w @ [payload]

  fun entries (w : t) = w

  fun checkpoint w n =
    if n <= 0 then w
    else List.drop (w, Int.min (n, List.length w))

  (* ---- CRC-32 (IEEE 802.3, reflected, poly 0xEDB88320) ---- *)

  val poly : Word32.word = 0wxEDB88320

  (* Per-byte table entry: fold the 8 shifts of the reflected algorithm. *)
  fun mkEntry n =
    let
      fun step (0, c) = c
        | step (k, c) =
            let
              val c' =
                if Word32.andb (c, 0w1) = 0w1
                then Word32.xorb (Word32.>> (c, 0w1), poly)
                else Word32.>> (c, 0w1)
            in step (k - 1, c') end
    in
      step (8, Word32.fromInt n)
    end

  val table : Word32.word vector = Vector.tabulate (256, mkEntry)

  (* CRC-32 with the conventional init/xorout of 0xFFFFFFFF. *)
  fun crc32 (s : string) : Word32.word =
    let
      val n = String.size s
      fun loop (i, crc) =
        if i >= n then crc
        else
          let
            val b = Word32.fromInt (Char.ord (String.sub (s, i)))
            val idx = Word32.toInt (Word32.andb (Word32.xorb (crc, b), 0wxFF))
            val crc' =
              Word32.xorb (Word32.>> (crc, 0w8), Vector.sub (table, idx))
          in loop (i + 1, crc') end
    in
      Word32.xorb (loop (0, 0wxFFFFFFFF), 0wxFFFFFFFF)
    end

  (* ---- big-endian 32-bit (de)serialization ---- *)

  fun putW32 (w : Word32.word) : string =
    let
      fun byte k =
        Char.chr (Word32.toInt (Word32.andb (Word32.>> (w, k), 0wxFF)))
    in
      String.implode [byte 0w24, byte 0w16, byte 0w8, byte 0w0]
    end

  (* Read a big-endian Word32 at offset `off`; caller guarantees 4 bytes. *)
  fun getW32 (s, off) : Word32.word =
    let
      fun b k =
        Word32.<< (Word32.fromInt (Char.ord (String.sub (s, off + k))),
                   Word.fromInt (8 * (3 - k)))
    in
      Word32.orb (Word32.orb (b 0, b 1), Word32.orb (b 2, b 3))
    end

  (* ---- framing ---- *)

  (* The checksum stored after a payload. An empty payload has nothing to
     checksum and crc32 "" = 0, which would make eight NUL bytes a valid record
     and a zero-filled file tail a run of committed empty entries. Its checksum
     is therefore taken over the record's four (zero) length bytes. *)
  val emptyCrc = crc32 "\000\000\000\000"
  fun recordCrc payload = if payload = "" then emptyCrc else crc32 payload

  fun encodeRecord payload =
    String.concat [putW32 (Word32.fromInt (String.size payload)), payload,
                   putW32 (recordCrc payload)]

  fun encode (w : t) =
    String.concat (List.map encodeRecord w)

  (* Walk records front-to-back until the input ends or a record is damaged,
     keeping the intact ones and the offset just past the last of them.

     Logs written before `emptyCrc` existed store an empty entry as eight NUL
     bytes. Such a record is indistinguishable from zero fill until a record
     that is not all zeros follows it, so `good`, the last known-good state
     (offset, reversed entries), does not advance over it; `acc` does. *)
  fun recover s =
    let
      val total = String.size s
      fun loop (off, acc, good as (goodOff, goodAcc)) =
        let
          (* with NUL records pending, the damage starts at the first of them *)
          fun finish stop =
            {log = List.rev goodAcc, validBytes = goodOff,
             stop = if goodOff = off then stop else BadCrc}
        in
          if off = total then finish Clean
          else if total - off < 4 then finish ShortHeader
          else
            let
              (* Compare the declared length against the bytes that remain in
                 LargeInt: on MLton `Int` is 32-bit, so a crafted huge length
                 would make `Word32.toInt` raise `Overflow`, and on Poly/ML an
                 input over 4 GiB has a `remaining` that would wrap in Word32. *)
              val lenW = getW32 (s, off)
              val payOff = off + 4
              val remaining = total - payOff
            in
              if Word32.toLargeInt lenW > LargeInt.fromInt remaining then finish ShortPayload
              else
                let
                  val len = Word32.toInt lenW  (* <= remaining, so it fits Int *)
                in
                  if remaining - len < 4 then finish ShortTrailer
                  else
                    let
                      val payload = String.substring (s, payOff, len)
                      val stored = getW32 (s, payOff + len)
                      val next = payOff + len + 4
                      val acc' = payload :: acc
                    in
                      if stored = recordCrc payload
                      then loop (next, acc', (next, acc'))
                      else if len = 0 andalso stored = 0w0
                      then loop (next, acc', good)
                      else finish BadCrc
                    end
                end
            end
        end
    in
      loop (0, [], (0, []))
    end

  (* Strict decode: anything but a clean end raises `Corrupt`, so a truncated
     tail is rejected, not dropped. *)
  fun decode s =
    case recover s of
        {log, stop = Clean, ...} => log
      | {stop = ShortHeader, ...} =>
          raise Corrupt "truncated record header (need 4-byte length)"
      | {stop = ShortPayload, ...} =>
          raise Corrupt "truncated payload (length exceeds remaining bytes)"
      | {stop = ShortTrailer, ...} =>
          raise Corrupt "truncated record (missing 4-byte CRC trailer)"
      | {stop = BadCrc, ...} =>
          raise Corrupt "CRC mismatch (record corrupted)"

  fun replay s = entries (decode s)
end
