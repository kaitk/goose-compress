// What the levels match differently, in fixed-Huffman streams Python's zlib
// decompresses to their input.
import std;
import compress from "../../";
import check from "../";

// Checks `data` at `levels` gives `want`: its bytes at the first level, and
// the same at each of the rest.
fn at_levels(label: const u8[:], data: const u8[:], levels: const i64[:], want: const i64[:]) {
    let first = check::raw(data, levels[0]);
    check::bytes(str(label, ", level ", levels[0]), first, want);
    for level in levels[1..] {
        check::that(str(label, ", level ", level, ": the same"), check::raw(data, level) == first);
    }
}

fn main() {
    // At the last "abcdefgh", every level from 2 follows the hash chain past
    // "abcd" at distance 9 to a match of 8 at 18. Level 1 compares only the
    // first candidate, "abcd", and one byte on finds "bcdefgh", which it takes
    // after a literal; it doesn't hash inside the earlier match, so its "bcd"
    // isn't a candidate.
    let two = "abcdefgh1abcdXYZW2abcdefgh";
    at_levels("2 matches", two, [2, 3, 4, 5, 6, 7, 8, 9], [
        0x4b, 0x4c, 0x4a, 0x4e, 0x49, 0x4d, 0x4b, 0xcf, 0x30, 0x04, 0x31, 0x22, 0x22,
        0xa3, 0xc2, 0x8d, 0x60, 0x22, 0x00]);
    at_levels("2 matches", two, [1], [
        0x4b, 0x4c, 0x4a, 0x4e, 0x49, 0x4d, 0x4b, 0xcf, 0x30, 0x04, 0x31, 0x22, 0x22,
        0xa3, 0xc2, 0x8d, 0x12, 0xa1, 0x22, 0x00]);
    // With a third "abcd", past two candidates of 4 to a match of 8 at 27.
    let three = "abcdefgh1abcdXYZW2abcdQRST3abcdefgh";
    at_levels("3 matches", three, [2, 3, 4, 5, 6, 7, 8, 9], [
        0x4b, 0x4c, 0x4a, 0x4e, 0x49, 0x4d, 0x4b, 0xcf, 0x30, 0x04, 0x31, 0x22, 0x22,
        0xa3, 0xc2, 0x8d, 0x40, 0x8c, 0xc0, 0xa0, 0xe0, 0x10, 0x63, 0x98, 0x14, 0x00]);
    at_levels("3 matches", three, [1], [
        0x4b, 0x4c, 0x4a, 0x4e, 0x49, 0x4d, 0x4b, 0xcf, 0x30, 0x04, 0x31, 0x22, 0x22,
        0xa3, 0xc2, 0x8d, 0x40, 0x8c, 0xc0, 0xa0, 0xe0, 0x10, 0xe3, 0x44, 0xa8, 0x14,
        0x00]);

    // At the last "abcdefgh", greedy levels take "abcd" at distance 13, then
    // "efgh" at 9. Lazy levels, 1, 2, and from 5, find a match of 7 one byte on
    // better: a literal "a", then "bcdefgh" at 9.
    let lazy = "abcdXbcdefghYabcdefgh";
    at_levels("lazy", lazy, [3, 4], [
        0x4b, 0x4c, 0x4a, 0x4e, 0x89, 0x48, 0x4a, 0x4e, 0x49, 0x4d, 0x4b, 0xcf, 0x88,
        0x04, 0x71, 0x40, 0x0c, 0x00]);
    at_levels("lazy", lazy, [1, 2, 5, 6, 7, 8, 9], [
        0x4b, 0x4c, 0x4a, 0x4e, 0x89, 0x48, 0x4a, 0x4e, 0x49, 0x4d, 0x4b, 0xcf, 0x88,
        0x4c, 0x84, 0x32, 0x00]);
}
