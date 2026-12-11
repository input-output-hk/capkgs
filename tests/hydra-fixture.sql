insert into users (username, emailaddress, password) values ('admin', 'a@b', '');
insert into projects (name, displayname, owner) values ('o-r', 'o/r', 'admin'), ('other', 'x', 'admin');
insert into jobsets (name, id, project, emailoverride, type, flake) values
  ('1-0-0', 1, 'o-r', '', 1, 'git+https://github.com/o/r?rev=x'),
  ('main', 2, 'o-r', '', 1, 'git+https://github.com/o/r'),
  ('1-0-0', 3, 'other', '', 1, 'git+https://github.com/x/y'),
  ('noeval', 4, 'o-r', '', 1, 'git+https://github.com/o/r');
insert into jobsetevals (id, jobset_id, timestamp, checkouttime, evaltime, hasnewbuilds, hash, flake) values
  (10, 1, 100, 0, 0, 1, 'h1', 'git+https://github.com/o/r?rev=0123456789abcdef0123456789abcdef01234567&submodules=1'),
  (11, 2, 200, 0, 0, 1, 'h2', 'git+https://github.com/o/r?rev=0123456789abcdef0123456789abcdef01234567&submodules=1'),
  (12, 2, 300, 0, 0, 1, 'h3', 'git+https://github.com/o/r?rev=1123456789abcdef0123456789abcdef01234567&submodules=1'),
  (13, 3, 300, 0, 0, 1, 'h4', 'git+https://github.com/x/y?rev=1123456789abcdef0123456789abcdef01234567');
-- 100: ok a; 101: failed b; 102: unfinished; 103: unconfigured job; 104: ok, old eval of main;
-- 105: main's ok b, built earlier by tag jobset 1 (shared member)
insert into builds (id, finished, timestamp, jobset_id, job, drvpath, system, buildstatus, starttime, stoptime) values
  (100, 1, 0, 1, 'x86_64-linux.a', '/nix/store/d-a.drv', 'x86_64-linux', 0, 1, 1),
  (101, 1, 0, 1, 'x86_64-linux.b', '/nix/store/d-b.drv', 'x86_64-linux', 1, 1, 1),
  (102, 0, 0, 2, 'x86_64-linux.a', '/nix/store/d-a2.drv', 'x86_64-linux', null, null, null),
  (103, 1, 0, 1, 'x86_64-linux.zzz', '/nix/store/d-z.drv', 'x86_64-linux', 0, 1, 1),
  (104, 1, 0, 2, 'x86_64-linux.a', '/nix/store/d-a3.drv', 'x86_64-linux', 0, 1, 1),
  (105, 1, 0, 1, 'x86_64-linux.b', '/nix/store/d-b2.drv', 'x86_64-linux', 0, 1, 1);
insert into buildoutputs (build, name, path) values
  (100, 'out', '/nix/store/0123456789abcdfghijklmnpqrsvwxyz-a-1.0'),
  (100, 'doc', '/nix/store/2123456789abcdfghijklmnpqrsvwxyz-a-1.0-doc'),
  (101, 'out', '/nix/store/3123456789abcdfghijklmnpqrsvwxyz-b'),
  (102, 'out', '/nix/store/4123456789abcdfghijklmnpqrsvwxyz-a'),
  (103, 'out', '/nix/store/5123456789abcdfghijklmnpqrsvwxyz-z'),
  (104, 'out', '/nix/store/6123456789abcdfghijklmnpqrsvwxyz-a'),
  (105, 'out', '/nix/store/7123456789abcdfghijklmnpqrsvwxyz-b');
insert into jobsetevalmembers (eval, build, isnew) values
  (10, 100, 1), (10, 101, 1), (10, 103, 1),
  (11, 104, 1),
  (12, 102, 1), (12, 105, 0);
