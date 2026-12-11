// runtime-debug: with Goose's debug checks, which abort on an `as` that changes
// a value, the package's globals initialize and both formats code as without.
import std;
import compress from "../../";
import check from "../";

fn main() {
    let words = check::five_byte_words();
    check::eq("zstd level 1: length", check::zstd(words).len, 81);
    check::eq("zstd level 3: length", check::zstd(words, 3).len, 57);
    let far = check::far_repeats();
    check::eq("raw level 1: length", check::raw(far, 1).len, 33725);
    check::eq("raw level 6: length", check::raw(far, 6).len, 33524);
}
