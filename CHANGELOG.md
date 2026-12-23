# Changelog

## Unreleased

- Search non-ASCII files and long lines with many matches in linear instead of
  quadratic time.
- Raise errors from the block given to `Walker#each`. `Errno::ENOENT`,
  `Errno::EACCES`, and `Errno::ELOOP` raised there were swallowed.
- Skip file names that are not valid in the file system encoding, protected
  directories on macOS, sockets, and `paths` entries that cannot exist. Each of
  them aborted the complete search.

## 0.1.0 - 2026-09-15

- Initial release
