---
name: canned-answer-is-a-captured-sample
description: >-
  MUST be used when canning a system boundary's output in a test — an
  `ls -le` or `getfacl` listing, a `stat` line, a CLI's JSON, a forge's
  response — for a reader that parses it, or when a reader of a fact dev
  wrote is being tested only against the string dev wrote.
---

# A canned answer is a sample the system printed, never the input dev wrote

A reader of a boundary parses what the system prints, and the system
may print a fact in a different vocabulary than the one dev wrote it in:
the fixture must be a line captured from the real system (quoted in the
test with where it came from), never the argument dev handed the write.
A fixture derived from the write tests the reader against dev's own
assumption, so the write path, the read path and the test all agree
while the host reads red.

```ruby
# WRONG: the ACE string the grant passes to `chmod +a`, echoed back
["ls", "-led", locks] => " 0: group:dev allow read,write,append,file_inherit\n"

# RIGHT: what `ls -led` prints for a directory on a converged Mac
["ls", "-led", locks] => " 0: group:dev allow list,add_file,add_subdirectory,file_inherit\n"
```

Keep one row in the write's dialect only when the reader must accept it
too, and say why.

learned-from: dev#1090 (`dev runner status` red on every converged Mac:
the reader and its fixture both carried the file-dialect rights the
grant wrote; macOS prints a directory's synonyms). Same genus as dev#622
(a converge step trusting a mode it never read).
date: 2026-12-18
