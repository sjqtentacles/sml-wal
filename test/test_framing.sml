(* test_framing.sml -- strict decode: truncation and CRC-mismatch rejection.

   `decode` is documented to *reject* (raise `Wal.Corrupt`) rather than
   silently drop a damaged tail. We exercise:
     - a truncated final record (payload cut short of its declared length),
     - a missing/short 4-byte CRC trailer,
     - a header that over-claims its length,
     - a flipped payload byte (CRC mismatch),
     - a corrupted stored CRC field. *)

structure FramingTests =
struct
  open Support
  structure W = Wal

  fun run () =
    let
      val good = W.encode (ofList ["one", "two", "three"])

      val () = Harness.section "well-formed framing decodes"
      val () = Harness.checkStringList "sanity: good stream replays"
                 (["one", "two", "three"], W.replay good)
      (* hand-assembled records agree with encode (the framing is what we test). *)
      val handmade = goodRecord "one" ^ goodRecord "two" ^ goodRecord "three"
      val () = Harness.checkString "hand-framed = encode" (good, handmade)

      val () = Harness.section "truncated tail is rejected"
      (* drop the final byte: the last CRC trailer is now short. *)
      val cutCrc = String.substring (good, 0, String.size good - 1)
      val () = Harness.checkRaises "short final CRC raises"
                 (fn () => W.decode cutCrc)
      (* a record header claiming 5 bytes but only 2 follow. *)
      val cutPayload = be32 5 ^ "ab"
      val () = Harness.checkRaises "payload shorter than length raises"
                 (fn () => W.decode cutPayload)
      (* header itself truncated to < 4 bytes. *)
      val () = Harness.checkRaises "sub-header trailing bytes raise"
                 (fn () => W.decode (good ^ "\000\000"))
      (* a valid first record followed by a truncated second is still rejected,
         and is NOT silently treated as a one-entry log. *)
      val partial = goodRecord "alpha" ^ be32 10 ^ "short"
      val () = Harness.checkRaises "good record + truncated record raises"
                 (fn () => W.decode partial)

      val () = Harness.section "CRC mismatch is rejected"
      (* flip a payload byte but keep the original (now wrong) CRC. *)
      val bad = frame ("XXX", crcField "one")  (* CRC of "one", payload "XXX" *)
      val () = Harness.checkRaises "payload/CRC mismatch raises"
                 (fn () => W.decode bad)
      (* keep the payload, corrupt the stored CRC field. *)
      val badCrc = frame ("one", be32 0)
      val () = Harness.checkRaises "wrong stored CRC raises"
                 (fn () => W.decode badCrc)

      val () = Harness.section "Corrupt carries a message"
      val raisedMsg =
        (W.decode badCrc; "")
        handle W.Corrupt m => m | _ => "wrong-exn"
      val () = Harness.check "Corrupt message is non-empty"
                 (raisedMsg <> "" andalso raisedMsg <> "wrong-exn")

      val () = Harness.section "zero-filled bytes are not records"
      fun corrupt s =
        (ignore (W.decode s); false) handle W.Corrupt _ => true | _ => false
      fun nuls n = CharVector.tabulate (n, fn _ => #"\000")
      val () = Harness.check "8 NULs" (corrupt (nuls 8))
      val () = Harness.check "16 NULs" (corrupt (nuls 16))
      val () = Harness.check "good record then 24 NULs"
                 (corrupt (goodRecord "SET x=1" ^ nuls 24))
      val () = Harness.checkString "empty entry carries the CRC of its length bytes"
                 (be32 0 ^ be32w 0wx2144DF1C, W.encode (ofList [""]))

      val () = Harness.section "recover keeps the intact prefix"
      fun stopName W.Clean = "Clean"
        | stopName W.ShortHeader = "ShortHeader"
        | stopName W.ShortPayload = "ShortPayload"
        | stopName W.ShortTrailer = "ShortTrailer"
        | stopName W.BadCrc = "BadCrc"
      fun rec' s =
        let val {log, validBytes, stop} = W.recover s
        in String.concatWith "," (W.entries log) ^ "|" ^ Int.toString validBytes
           ^ "|" ^ stopName stop end
      (* records of "one", "two", "three" end at offsets 11, 22 and 35 *)
      val () = Harness.checkString "whole log" ("one,two,three|35|Clean", rec' good)
      val () = Harness.checkString "empty input" ("|0|Clean", rec' "")
      val () = Harness.checkString "cut at a record boundary"
                 ("one,two|22|Clean", rec' (String.substring (good, 0, 22)))
      val () = Harness.checkString "cut in a length field"
                 ("one,two|22|ShortHeader", rec' (String.substring (good, 0, 25)))
      val () = Harness.checkString "cut in a payload"
                 ("one,two|22|ShortPayload", rec' (String.substring (good, 0, 30)))
      val () = Harness.checkString "cut in a CRC"
                 ("one,two|22|ShortTrailer", rec' cutCrc)
      val () = Harness.checkString "bad CRC in the first record"
                 ("|0|BadCrc", rec' (badCrc ^ good))
      val () = Harness.checkString "zero-filled tail"
                 ("one,two,three|35|BadCrc", rec' (good ^ nuls 64))
      val () = Harness.checkString "length field above 2^31"
                 ("one,two,three|35|ShortPayload", rec' (good ^ be32w 0wxFFFFFFFF ^ "xyz"))

      val () = Harness.section "empty entries of older logs (eight NUL bytes)"
      val old0 = nuls 8
      val a = goodRecord "a" and b = goodRecord "b"        (* 9 bytes each *)
      val new0 = W.encode (ofList [""])
      val () = Harness.checkStringList "before a non-empty record"
                 (["a", "", "b"], W.replay (a ^ old0 ^ b))
      val () = Harness.checkStringList "first in the log, and in a run"
                 (["", "", "", "b"], W.replay (old0 ^ old0 ^ old0 ^ b))
      val () = Harness.checkStringList "before a new empty record"
                 (["", ""], W.replay (old0 ^ new0))
      val () = Harness.checkString "recover reads them too"
                 ("a,,b|26|Clean", rec' (a ^ old0 ^ b))
      val () = Harness.check "at the end they are rejected" (corrupt (a ^ old0))
      val () = Harness.checkString "recover stops before the first at the end"
                 ("a,,b|26|BadCrc", rec' (a ^ old0 ^ b ^ old0 ^ old0))
      val () = Harness.checkString "recover stops before one that precedes a torn record"
                 ("a|9|BadCrc", rec' (a ^ old0 ^ String.substring (b, 0, 7)))
      val () = Harness.checkString "recover stops before one that precedes a bad CRC"
                 ("a|9|BadCrc", rec' (a ^ old0 ^ badCrc ^ b))
      val () = Harness.check "zeros out of step with the records"
                 (List.all (fn n => corrupt (a ^ nuls n ^ b)) [1, 2, 3, 4, 5, 6, 7, 9, 12, 15])

      val () = Harness.section "zero-filled from any offset"
      (* what a file system leaves when only the first n bytes reached the disk *)
      val mixed = W.encode (ofList ["one", "", "", "two", "\000\000\000\000", ""])
      val ends = [0, 11, 19, 27, 38, 50, 58]
      val payloads = ["one", "", "", "two", "\000\000\000\000", ""]
      fun zeroOk pad n =
        let
          val s = String.substring (mixed, 0, n) ^ nuls pad
          val {log, validBytes, stop} = W.recover s
          (* a record is intact iff all its bytes are, zero fill included *)
          fun intact e = String.substring (mixed, 0, e) =
                         String.substring (s, 0, Int.min (e, String.size s))
          val k = List.length (List.filter intact ends) - 1
        in
          W.entries log = List.take (payloads, k)
          andalso validBytes = List.nth (ends, k)
          andalso (stop = W.Clean) = (validBytes = String.size s)
        end
      fun everyOffset f = List.all f (List.tabulate (String.size mixed + 1, fn n => n))
      val () = Harness.checkInt "log size" (58, String.size mixed)
      val () = Harness.check "truncated at every offset" (everyOffset (zeroOk 0))
      val () = Harness.check "then 1 to 40 NUL bytes"
                 (List.all (fn p => everyOffset (zeroOk p)) (List.tabulate (40, fn i => i + 1)))
      val () = Harness.check "zero-filled to the original size"
                 (everyOffset (fn n => zeroOk (String.size mixed - n) n))

      val () = Harness.section "truncated at any offset"
      fun cutOk n =
        let val {log, validBytes, stop} = W.recover (String.substring (good, 0, n))
            val k = if n >= 35 then 3 else if n >= 22 then 2 else if n >= 11 then 1 else 0
        in
          W.entries log = List.take (["one", "two", "three"], k)
          andalso validBytes = List.nth ([0, 11, 22, 35], k)
          andalso (stop = W.Clean) = (n = validBytes)
          andalso W.encode log = String.substring (good, 0, validBytes)
        end
      val () = Harness.check "every cut point"
                 (List.all cutOk (List.tabulate (String.size good + 1, fn n => n)))
    in
      ()
    end
end
