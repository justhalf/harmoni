-- Install once on a dedicated, empty D1 database. Private booth intake only.
-- Never replace another archive, bootstrap credentials, or touch publication tables here.
CREATE TABLE booth_site (
  id INTEGER PRIMARY KEY CHECK(id=1),
  protocol TEXT NOT NULL,
  site TEXT NOT NULL UNIQUE,
  verifier TEXT NOT NULL,
  setup_probe TEXT
);
CREATE TABLE authority (
  id INTEGER PRIMARY KEY CHECK(id=1),
  mode TEXT NOT NULL CHECK(mode IN ('BOOTH','ARCHIVE','RECOVERY','TRANSFERRING')),
  generation INTEGER NOT NULL CHECK(generation>0),
  owner TEXT NOT NULL DEFAULT '',
  lease_until INTEGER NOT NULL DEFAULT 0,
  tid TEXT, source TEXT, target TEXT, deadline INTEGER, proof TEXT,
  CHECK(mode!='BOOTH' OR (owner<>'' AND lease_until>0)),
  CHECK(mode!='TRANSFERRING' OR (tid IS NOT NULL AND deadline IS NOT NULL AND
    ((source='BOOTH' AND target='ARCHIVE') OR (source IN ('ARCHIVE','RECOVERY') AND target='BOOTH'))))
);
INSERT INTO authority(id,mode,generation) VALUES(1,'ARCHIVE',1);
CREATE TABLE transitions (
  generation INTEGER PRIMARY KEY, tid TEXT UNIQUE, mode TEXT NOT NULL,
  owner TEXT NOT NULL, proof TEXT, committed INTEGER NOT NULL DEFAULT(unixepoch())
);
CREATE TRIGGER changed_owner AFTER UPDATE OF generation ON authority WHEN NEW.generation<>OLD.generation BEGIN
  SELECT CASE WHEN NEW.generation<>OLD.generation+1 THEN RAISE(ABORT,'bad generation') END;
  INSERT INTO transitions(generation,tid,mode,owner,proof)
    VALUES(NEW.generation,OLD.tid,NEW.mode,NEW.owner,NEW.proof);
END;

-- A content-addressed chunk without a receipt is private staging, never an accepted backup.
CREATE TABLE booth_parts (
  hash TEXT PRIMARY KEY CHECK(length(hash)=64),
  body TEXT NOT NULL CHECK(json_valid(body) AND length(CAST(body AS BLOB))<=256000)
);
CREATE TRIGGER fixed_part BEFORE UPDATE ON booth_parts BEGIN SELECT RAISE(ABORT,'immutable part'); END;
CREATE TRIGGER keep_part BEFORE DELETE ON booth_parts BEGIN SELECT RAISE(ABORT,'immutable part'); END;

-- The archive side installs a barrier in the transaction that changes a protected
-- service (online correction, hold, release, revocation or delivery). Reconciliation
-- must explicitly settle it. Booth uploads must never clear these barriers.
CREATE TABLE booth_barriers (
  day TEXT NOT NULL, sid TEXT NOT NULL, reason TEXT NOT NULL,
  PRIMARY KEY(day,sid)
);
CREATE TABLE booth_receipts (
  op TEXT PRIMARY KEY, site TEXT NOT NULL REFERENCES booth_site(site),
  day TEXT NOT NULL, sid TEXT NOT NULL,
  seq INTEGER NOT NULL CHECK(seq>0),
  parent TEXT NOT NULL, digest TEXT NOT NULL CHECK(length(digest)=64),
  manifest TEXT NOT NULL CHECK(json_valid(manifest) AND json_type(manifest)='array'
                                AND json_array_length(manifest)>0),
  members TEXT NOT NULL CHECK(json_valid(members) AND json_type(members)='array'),
  signature TEXT NOT NULL CHECK(length(signature)=64),
  generation INTEGER NOT NULL, host TEXT NOT NULL,
  stopped INTEGER NOT NULL CHECK(stopped IN (0,1)),
  saved INTEGER NOT NULL DEFAULT(unixepoch()),
  UNIQUE(day,sid,seq)
);
CREATE INDEX booth_service ON booth_receipts(sid,day);
CREATE TABLE booth_heads (
  day TEXT NOT NULL, sid TEXT NOT NULL, op TEXT NOT NULL REFERENCES booth_receipts(op),
  seq INTEGER NOT NULL, digest TEXT NOT NULL, PRIMARY KEY(day,sid)
);
CREATE UNIQUE INDEX booth_service_day ON booth_heads(sid) WHERE sid<>'';
CREATE TRIGGER commit_booth_receipt AFTER INSERT ON booth_receipts BEGIN
  SELECT CASE WHEN NOT EXISTS (
    SELECT 1 FROM authority WHERE id=1 AND generation=NEW.generation AND
    ((NEW.stopped=1 AND mode IN ('ARCHIVE','RECOVERY')) OR
     (NEW.stopped=0 AND mode='BOOTH' AND owner=NEW.host AND lease_until>unixepoch()+20))
  ) THEN RAISE(ABORT,'authority changed') END;
  SELECT CASE WHEN EXISTS (
    SELECT 1 FROM booth_barriers WHERE day=NEW.day AND (sid='' OR NEW.sid='' OR sid=NEW.sid)
  ) THEN RAISE(ABORT,'review required') END;
  SELECT CASE WHEN NEW.parent<>coalesce(
    (SELECT digest FROM booth_heads WHERE day=NEW.day AND sid=NEW.sid),'')
    OR NEW.seq<=coalesce((SELECT seq FROM booth_heads WHERE day=NEW.day AND sid=NEW.sid),0)
    THEN RAISE(ABORT,'stale parent') END;
  SELECT CASE WHEN EXISTS (
    SELECT 1 FROM json_each(NEW.manifest) m LEFT JOIN booth_parts p ON p.hash=m.value
    WHERE p.hash IS NULL
  ) THEN RAISE(ABORT,'incomplete backup') END;
  SELECT CASE WHEN (NEW.sid='' AND json_array_length(NEW.members)=0)
    OR (NEW.sid<>'' AND json_array_length(NEW.members)<>0)
    OR EXISTS (
      SELECT 1 FROM json_each(NEW.members) m LEFT JOIN booth_heads b
      ON b.day=NEW.day AND b.sid<>'' AND b.sid=json_extract(m.value,'$.sid')
        AND b.digest=json_extract(m.value,'$.digest')
      WHERE b.op IS NULL
    ) THEN RAISE(ABORT,'incomplete day') END;
  INSERT INTO booth_heads(day,sid,op,seq,digest) VALUES(NEW.day,NEW.sid,NEW.op,NEW.seq,NEW.digest)
    ON CONFLICT(day,sid) DO UPDATE SET op=excluded.op,seq=excluded.seq,digest=excluded.digest;
END;
CREATE TRIGGER fixed_receipt BEFORE UPDATE ON booth_receipts BEGIN SELECT RAISE(ABORT,'immutable receipt'); END;

-- Publication and mail are completely separate. A day is confirmed only after
-- its transfer has committed, even if all service batches already have receipts.
CREATE TABLE booth_transfers (
  tid TEXT PRIMARY KEY, generation INTEGER NOT NULL, host TEXT NOT NULL,
  stopped INTEGER NOT NULL CHECK(stopped IN (0,1)), proof TEXT NOT NULL,
  days TEXT NOT NULL CHECK(json_valid(days) AND json_type(days)='array'),
  committed INTEGER NOT NULL DEFAULT(unixepoch())
);
CREATE TABLE booth_confirmations (
  op TEXT PRIMARY KEY REFERENCES booth_receipts(op),
  tid TEXT NOT NULL REFERENCES booth_transfers(tid)
);
CREATE TRIGGER commit_booth_transfer AFTER INSERT ON booth_transfers BEGIN
  SELECT CASE WHEN NOT EXISTS (
    SELECT 1 FROM authority WHERE id=1 AND generation=NEW.generation AND
    ((NEW.stopped=1 AND mode IN ('ARCHIVE','RECOVERY')) OR
     (NEW.stopped=0 AND mode='BOOTH' AND owner=NEW.host AND lease_until>unixepoch()+20))
  ) THEN RAISE(ABORT,'authority changed') END;
  -- A signed batch can span several dates. Confirm each current, unblocked
  -- day only when the distinct matches cover both the manifest and the booth.
  INSERT INTO booth_confirmations(op,tid)
    SELECT r.op,NEW.tid FROM json_each(NEW.days) t
    JOIN booth_receipts r ON r.op=t.value AND r.sid=''
    JOIN booth_heads h ON h.day=r.day AND h.sid='' AND h.op=r.op
    JOIN json_each(r.members) m
    JOIN booth_heads b ON b.day=r.day AND b.sid<>'' AND b.sid=json_extract(m.value,'$.sid')
      AND b.digest=json_extract(m.value,'$.digest')
    WHERE NOT EXISTS (SELECT 1 FROM booth_barriers WHERE day=r.day)
    GROUP BY r.op
    HAVING count(DISTINCT b.sid)=json_array_length(r.members)
       AND count(DISTINCT b.sid)=(SELECT count(*) FROM booth_heads WHERE day=r.day AND sid<>'');
  -- A single atomic release avoids a second, ambiguous freeze/finish round-trip.
  UPDATE authority SET tid=NEW.tid WHERE id=1 AND NEW.stopped=0;
  UPDATE authority SET mode='ARCHIVE',generation=generation+1,owner='',lease_until=0,
    tid=NULL,source=NULL,target=NULL,deadline=NULL,proof=NEW.proof
    WHERE id=1 AND NEW.stopped=0;
END;
CREATE TRIGGER fixed_transfer BEFORE UPDATE ON booth_transfers BEGIN SELECT RAISE(ABORT,'immutable transfer'); END;
