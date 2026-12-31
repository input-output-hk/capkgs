insert into users (username, emailaddress, password) values ('admin', 'a@b', '');
insert into projects (name, displayname, owner) values ('o-r', 'o/r', 'admin'), ('other', 'x', 'admin');
insert into jobsets (name, id, project, emailoverride, type, flake) values
  ('1-0-0', 1, 'o-r', '', 1, 'git+https://github.com/o/r?rev=x'),
  ('2-0-0', 2, 'o-r', '', 1, 'git+https://github.com/o/r'),
  ('1-0-0', 3, 'other', '', 1, 'git+https://github.com/x/y'),
  ('noeval', 4, 'o-r', '', 1, 'git+https://github.com/o/r');
update jobsets set description='1.0.0 tag' where id=1;
update jobsets set description='2.0.0 tag' where id=2;
insert into jobsetevals (id, jobset_id, timestamp, checkouttime, evaltime, hasnewbuilds, hash, flake) values
  (10, 1, 100, 0, 0, 1, 'h1', 'git+https://github.com/o/r?rev=0123456789abcdef0123456789abcdef01234567&submodules=1'),
  (11, 2, 200, 0, 0, 1, 'h2', 'git+https://github.com/o/r?rev=0123456789abcdef0123456789abcdef01234567&submodules=1'),
  (12, 2, 300, 0, 0, 1, 'h3', 'git+https://github.com/o/r?rev=1123456789abcdef0123456789abcdef01234567&submodules=1'),
  (13, 3, 300, 0, 0, 1, 'h4', 'git+https://github.com/x/y?rev=1123456789abcdef0123456789abcdef01234567');
-- 100: ok a; 101: failed b; 102: unfinished; 103: unconfigured job; 104: old eval;
-- 105: tag 2's ok b, built earlier by tag jobset 1 (shared member)
insert into builds (id, finished, timestamp, jobset_id, job, drvpath, system, buildstatus, starttime, stoptime) values
  (100, 1, 0, 1, 'x86_64-linux.a', '/nix/store/d-a.drv', 'x86_64-linux', 0, 1, 1),
  (101, 1, 0, 1, 'x86_64-linux.b', '/nix/store/d-b.drv', 'x86_64-linux', 1, 1, 1),
  (102, 0, 0, 2, 'x86_64-linux.a', '/nix/store/d-a2.drv', 'x86_64-linux', null, null, null),
  (103, 1, 0, 1, 'x86_64-linux.zzz', '/nix/store/d-z.drv', 'x86_64-linux', 0, 1, 1),
  (104, 1, 0, 2, 'x86_64-linux.a', '/nix/store/d-a3.drv', 'x86_64-linux', 0, 1, 1),
  (105, 1, 0, 1, 'x86_64-linux.b', '/nix/store/d-b2.drv', 'x86_64-linux', 0, 1, 1);
update builds set nixname='a-1.0', description='A package', license='MIT, BSD' where id=100;
update builds set nixname='b' where id=105;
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
insert into projects (name, displayname, owner) values ('capkgs','pins','admin');
insert into jobsets (name,id,project,emailoverride,type,flake,description)
values ('o-r-pin',5,'capkgs','',1,'github:o/r/main','o/r pin pin');
insert into jobsetevals (id,jobset_id,timestamp,checkouttime,evaltime,hasnewbuilds,hash,flake)
values (14,5,400,0,0,1,'h5','github:o/r/1123456789abcdef0123456789abcdef01234567');
insert into jobsetevalmembers (eval,build,isnew) values (14,100,0);
-- The latest tag and pin reuse their previous members at a new revision.
insert into jobsetevals (id,jobset_id,timestamp,checkouttime,evaltime,hasnewbuilds,hash,flake) values
  (15,1,500,0,0,0,'h6','git+https://github.com/o/r?rev=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),
  (16,5,600,0,0,0,'h7','github:o/r/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
insert into jobsets (name,id,project,emailoverride,type,nixexprinput,nixexprpath)
values ('legacy',6,'capkgs','',0,'src','default.nix');
insert into jobsets (name,id,project,emailoverride,type,flake,description) values
  ('bad-source-pin',7,'capkgs','',1,'github:bad/source/main','bad/source pin pin'),
  ('branch',8,'o-r','',1,'github:o/r/main','main branch');
insert into jobsetevals (id,jobset_id,timestamp,checkouttime,evaltime,hasnewbuilds,hash) values
  (17,6,700,0,0,1,'legacy'), (18,7,800,0,0,1,'bad'), (19,8,900,0,0,1,'branch');
create role capkgs login;
grant select on all tables in schema public to capkgs;
alter role capkgs set default_transaction_read_only = on;
