# Changelog

## Unreleased

- Give the right context lines for a match in a file that starts with an empty line.
  Empty strings took the place of the first line.

## 0.1.2 - 2026-12-28

- Add `encodings:` to `Search`, which searches files in UTF-16, Shift_JIS, and other
  encodings instead of skipping them.
- Search with several workers up to 8 times faster when there are many matches.
  It was slower than a search with one worker.
- Resolve each directory once instead of once per file.
- Give each match in a file over 1 MB more time in proportion to the file's size.
  One large data file could stop a whole search with `Regexp::TimeoutError`.

## 0.1.1 - 2026-12-24

- Add `context:` to `Search`, which fills `Match#before` and `Match#after` with
  the lines around a match.
- Search non-ASCII files and long lines with many matches in linear instead of
  quadratic time.
- Raise errors from the block given to `Walker#each`. `Errno::ENOENT`,
  `Errno::EACCES`, and `Errno::ELOOP` raised there were swallowed.
- Skip file names that are not valid in the file system encoding, protected
  directories on macOS, sockets, and `paths` entries that cannot exist. Each of
  them aborted the complete search.
- Match `whole_word` patterns that start or end with punctuation, such as
  `foo(`, only where no word character touches them. They matched the opposite
  places before. Extended patterns ending in a comment no longer raise.
- Convert literal patterns to UTF-8 instead of failing on the first file.
- Leave a UTF-8 byte order mark out of the first line, so `^` matches after it.
  `byte_offset` still counts it.

## 0.1.0 - 2026-09-15

- Initial release
