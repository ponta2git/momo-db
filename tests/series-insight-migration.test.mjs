import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { test } from 'node:test';
import { createTestClient } from './notification-fixtures.mjs';
import { docker, snapshotDatabase, username } from './migration-fixtures.mjs';
import { migrateThrough } from './migration-prefix.mjs';
import { seedCanonicalSource } from './canonical-identity-fixtures.mjs';

const constraint = { code: '23514' };
const duplicate = { code: '23505' };
const mode = 'fill';
const version = 'fixture-a';

async function isolated(run) {
  const name = 'momo_db_test_insight_' + randomUUID().replaceAll('-', '').slice(0, 12);
  docker(['createdb', '-U', username, name]);
  const db = createTestClient(name);
  try { return await run(db, name); }
  finally { await db.end(); docker(['dropdb', '-U', username, name]); }
}

test('insight tail preserves the restored pre-existing database', () => isolated(async (source, name) => {
  await migrateThrough(source, 82);
  await seedCanonicalSource(source);
  await migrateThrough(source, 102);
  // Complete the legacy attendance flow before the pre-existing cutover guard.
  await source`UPDATE sessions SET status='COMPLETED'`;
  await source`UPDATE discord_notifications SET status='DELIVERED' WHERE family='attendance'`;
  await migrateThrough(source, 107);
  const before = await snapshotDatabase(source);
  const backup = docker(['pg_dump', '-U', username, '--format=custom', '--no-owner', '--no-acl', name]);
  await isolated(async (copy, copyName) => {
    docker(['pg_restore', '-U', username, '--exit-on-error', '--no-owner', '--no-acl', '-d', copyName], backup);
    assert.deepEqual(await snapshotDatabase(copy), before);
    await migrateThrough(copy, 111);
    const after = await snapshotDatabase(copy);
    const added = Object.keys(after.rows).filter(t => t.startsWith('series_insight_'));
    assert.equal(added.length, 8);
    for (const table of added) {
      assert.deepEqual(after.rows[table], []);
      delete after.rows[table];
    }
    assert.deepEqual(after.rows, before.rows);
    assert.deepEqual(after.history.slice(0, before.history.length), before.history);
    assert.equal(after.history.length, before.history.length + 4);
  });
}));

async function actor(db, role) {
  const id = randomUUID();
  await db`INSERT INTO momo_login_accounts(id,legacy_id,discord_user_id,display_name,role)
    VALUES (${id},${id},${id},'Fixture',${role})`;
  return id;
}

async function publication(db, admin) {
  const title = randomUUID(), artifact = randomUUID();
  const checksum = 'sha256:' + '0'.repeat(64);
  await db`INSERT INTO game_titles(id,legacy_id,name,layout_family)
    VALUES (${title},${title},${title},'momotetsu_2')`;
  await db`INSERT INTO series_analysis_artifacts
    (id,game_title_id,input_revision,algorithm_version,artifact_schema_version,source_input_checksum,
     root_checksum,aggregate_chunk_count,review_chunk_count,drilldown_chunk_count,match_context_chunk_count,
     encoded_bytes,decoded_bytes)
    VALUES (${artifact},${title},2,'fixture',2,${checksum},${checksum},1,0,0,0,2,2)`;
  await db`UPDATE series_analysis_artifacts SET status='published',published_at=now() WHERE id=${artifact}`;
  await db`INSERT INTO series_analysis_artifact_identities(id,legacy_id,game_title_id,legacy_game_title_id)
    VALUES (${artifact},${artifact},${title},${title})`;
  await db`INSERT INTO series_analysis_title_states
    (game_title_id,input_revision,algorithm_version,artifact_schema_version,current_artifact_id)
    VALUES (${title},2,'fixture',2,${artifact})`;
  await db`INSERT INTO series_insight_controls(game_title_id,config_key,changed_by)
    VALUES (${title},${version},${admin})`;
  return { title, artifact };
}

async function setup(db) {
  await migrateThrough(db, 111);
  const admin = await actor(db, 'admin'), user = await actor(db, 'user');
  const [{ month, past }] = await db`SELECT
    date_trunc('month',now() AT TIME ZONE 'Asia/Tokyo')::date::text AS month,
    (date_trunc('month',now() AT TIME ZONE 'Asia/Tokyo') - interval '1 month')::date::text AS past`;
  await db`INSERT INTO series_insight_budgets(month) VALUES (${month}),(${past})`;
  const f = { admin, user, month, past, ...await publication(db, admin) };
  await db`UPDATE series_insight_controls SET ocr_enabled=true,manual_enabled=true`;
  return f;
}

async function request(db, f, { who = f.user, source = randomUUID(), op = 'ocr', revision = 1, key = randomUUID() } = {}) {
  const id = randomUUID();
  if (op === 'ocr') {
    await db`INSERT INTO series_analysis_job_requests
      (id,legacy_id,game_title_id,legacy_game_title_id,input_revision,algorithm_version,artifact_schema_version,trigger)
      VALUES (${source},${source},${f.title},${f.title},${revision},'fixture',2,'match_mutation')
      ON CONFLICT DO NOTHING`;
  }
  await db`INSERT INTO series_insight_requests
    (id,game_title_id,requested_by,operation,idempotency_key_hash,request_hash,analysis_request_id,
      input_revision,max_targets,max_micros)
    VALUES (${id},${f.title},${who},${op},${key},'test',${op === 'ocr' ? source : null},
      ${revision},${op === 'ocr' ? null : 1},${op === 'ocr' ? null : 500})`;
  return id;
}

function reserve(db, f, caps, { month = f.month, member = randomUUID(), expected = caps.length, start = true, requests = null } = {}) {
  return db.begin(async tx => {
    const batch = randomUUID(), attempts = [];
    await tx`INSERT INTO series_insight_batches
      (id,game_title_id,artifact_id,config_key,mode,target_count,required_micros)
      VALUES (${batch},${f.title},${f.artifact},${version},${mode},${expected},${caps.reduce((a,b) => a+b, 0)})`;
    const participants = requests ?? [await request(tx, f)];
    for (const id of participants) {
      await tx`UPDATE series_insight_requests SET status='ready',artifact_id=${f.artifact}
        WHERE id=${id} AND status='waiting'`;
      await tx`UPDATE series_insight_requests SET status='attached',batch_id=${batch} WHERE id=${id}`;
    }
    for (const max of caps) {
      const attempt = randomUUID();
      await tx`INSERT INTO series_insight_attempts
        (id,batch_id,game_title_id,artifact_id,scope_key,member_id,binding,month,max_micros)
        VALUES (${attempt},${batch},${f.title},${f.artifact},'overall',
          ${attempts.length ? randomUUID() : member},'input',${month},${max})`;
      attempts.push(attempt);
    }
    if (start) await tx`UPDATE series_insight_batches SET status='running' WHERE id=${batch}`;
    return { batch, attempts, member };
  });
}

async function budget(db, month) {
  const [row] = await db`SELECT reserved_micros::int AS held,spent_micros::int AS spent
    FROM series_insight_budgets WHERE month=${month}`;
  return [row.held, row.spent];
}

async function lease(db, id, expired = false) {
  const claim = randomUUID();
  await db`UPDATE series_insight_attempts SET status='leased',lease_id=${claim},
    lease_until=clock_timestamp()+${expired ? '-1 minute' : '1 minute'}::interval WHERE id=${id}`;
  return claim;
}
function send(db, id) {
  return db`UPDATE series_insight_attempts SET status='sending' WHERE id=${id}`;
}
function finish(db, id, status, amount) {
  return db`UPDATE series_insight_attempts SET status=${status},lease_id=NULL,lease_until=NULL,
    failure_code=${['failed','unknown'].includes(status) ? 'test' : null},charged_micros=${amount},
    finished_at=CASE WHEN ${amount !== null}::boolean THEN clock_timestamp() END WHERE id=${id}`;
}

test('multiple OCR requests join one exact publication and cannot be revived', () => isolated(async db => {
  const f = await setup(db);
  const source = randomUUID(), key = randomUUID();
  const a = await request(db, f, { source, key }), b = await request(db, f, { revision: 2 });
  await assert.rejects(request(db, f, { source }), duplicate);
  await assert.rejects(request(db, f, { key }), duplicate);
  await assert.rejects(request(db, f, { op: 'fill' }), constraint);
  const manual = await request(db, f, { who: f.admin, op: 'fill' });
  const tooNew = await request(db, f, { revision: 3 });
  await assert.rejects(db`UPDATE series_insight_requests SET status='ready',artifact_id=${f.artifact}
    WHERE id=${tooNew}`, constraint);
  await db`UPDATE series_insight_requests SET status='failed',reason_code='test' WHERE id=${tooNew}`;
  await assert.rejects(db`UPDATE series_insight_requests SET status='waiting',reason_code=NULL WHERE id=${tooNew}`, constraint);
  await assert.rejects(reserve(db, f, [100]), constraint);
  await db`UPDATE series_insight_controls SET enabled=true`;
  await db`UPDATE series_insight_requests SET status='ready',artifact_id=${f.artifact} WHERE id IN ${db([a,b,manual])}`;
  const { batch } = await reserve(db, f, [250,250], { requests: [a,b] });
  const attached = await db`SELECT id FROM series_insight_requests WHERE batch_id=${batch}`;
  assert.equal(attached.length, 2);
  await assert.rejects(db`UPDATE series_insight_requests SET status='attached',batch_id=${batch} WHERE id=${manual}`, constraint);
  await db`DELETE FROM series_analysis_job_requests WHERE id=${source}`;
  assert.equal((await db`SELECT id FROM series_insight_requests WHERE batch_id=${batch}`).length, 2);
}));

test('admission is explicit, complete and serialized across titles', () => isolated(async db => {
  const f = await setup(db);
  const g = { ...f, ...await publication(db, f.admin) };
  await assert.rejects(request(db, g), constraint);
  await db`UPDATE series_insight_controls SET enabled=true,manual_enabled=true`;
  await request(db, g, { op: 'fill', who: f.admin });
  await assert.rejects(request(db, g), constraint);
  await db`UPDATE series_insight_controls SET ocr_enabled=true`;
  await assert.rejects(reserve(db, f, [100], { requests: [] }), constraint);
  await assert.rejects(reserve(db, f, [100], { expected: 2 }), constraint);
  await assert.rejects(reserve(db, f, [100], { start: false }), constraint);
  await assert.rejects(reserve(db, g, [10_000_000,10_000_001]), constraint);
  assert.deepEqual(await budget(db, f.month), [0,0]);
  assert.equal((await db`SELECT id FROM series_insight_attempts`).length, 0);
  const race = await Promise.allSettled([f,g].map(x => reserve(db, x, [6_000_000,6_000_000])));
  const winner = race.findIndex(r => r.status === 'fulfilled');
  assert.ok(winner >= 0);
  assert.equal(race[1 - winner].reason.constraint_name, 'insight_budget_bound');
  assert.deepEqual(await budget(db, f.month), [12_000_000,0]);
  await assert.rejects(reserve(db, [f,g][winner], [1]), duplicate);
  await reserve(db, [f,g][1 - winner], [8_000_000]);
  assert.deepEqual(await budget(db, f.month), [20_000_000,0]);
  await assert.rejects(db`UPDATE series_insight_budgets SET reserved_micros=0`, constraint);
  await assert.rejects(db`UPDATE series_insight_budgets SET limit_micros=20000001`, constraint);
  await assert.rejects(db`DELETE FROM series_insight_requests WHERE status='attached'`, constraint);
}));

test('leases, ambiguous delivery and settlement leave exactly one charge', () => isolated(async db => {
  const f = await setup(db);
  await db`UPDATE series_insight_controls SET enabled=true`;
  const { attempts: [a,b,c], batch, member } = await reserve(db, f, [500,500,500]);
  const old = await lease(db, a, true);
  await assert.rejects(send(db, a), constraint);
  await db`UPDATE series_insight_attempts SET status='queued',lease_until=NULL,lease_id=NULL WHERE id=${a}`;
  await lease(db, a);
  assert.equal((await db`UPDATE series_insight_attempts SET status='sending' WHERE id=${a} AND lease_id=${old}`).count, 0);
  await send(db, a);
  await lease(db, b);
  await assert.rejects(send(db, b), duplicate);
  await assert.rejects(finish(db, a, 'cancelled', 0), constraint);
  await finish(db, a, 'unknown', null);
  await send(db, b);
  await assert.rejects(finish(db, b, 'failed', 501), constraint);
  await finish(db, b, 'failed', 70);
  await assert.rejects(finish(db, b, 'failed', 70), constraint);
  await finish(db, c, 'cancelled', 0);
  await db`UPDATE series_insight_batches SET status='failed', finished_at=now() WHERE id=${batch}`;
  assert.deepEqual(await budget(db, f.month), [500,70]);
  await assert.rejects(reserve(db, f, [10], { member }), duplicate);
  const account = (action, basis, amount, actor = f.admin) => db`INSERT INTO series_insight_settlements
    (attempt_id,action,basis,amount_micros,decided_by,reason_code)
    VALUES (${a},${action},${basis},${amount},${actor},'receipt')`;
  await assert.rejects(account('resolve', 'usage', 20, f.user), constraint);
  await assert.rejects(account('resolve', 'maximum', 20), constraint);
  await assert.rejects(account('correct', 'usage', 20), constraint);
  await account('resolve', 'maximum', 500);
  assert.deepEqual(await budget(db, f.month), [0,570]);
  await account('correct', 'usage', 20);
  assert.deepEqual(await budget(db, f.month), [0,90]);
  await assert.rejects(account('correct', 'usage', 30), duplicate);
  await assert.rejects(db`DELETE FROM series_insight_settlements WHERE attempt_id=${a}`, constraint);
  await assert.rejects(db`DELETE FROM series_insight_attempts WHERE id=${a}`, constraint);
  assert.equal((await db`SELECT * FROM series_insight_attempts WHERE status='queued'`).length, 0);
}));

test('month rollover does not move sent charges or partially fund unsent members', () => isolated(async db => {
  const f = await setup(db);
  await db`UPDATE series_insight_controls SET enabled=true`;
  const { attempts: [a,b], batch } = await reserve(db, f, [450,500], { month: f.past });
  await db`UPDATE series_insight_budgets SET limit_micros=900 WHERE month=${f.month}`;
  const rollover = () => db`UPDATE series_insight_attempts SET month=${f.month} WHERE batch_id=${batch}`;
  await assert.rejects(rollover(), constraint);
  await assert.rejects(db`UPDATE series_insight_attempts SET month=${f.month} WHERE id=${a}`, constraint);
  assert.deepEqual(await budget(db, f.past), [950,0]);
  assert.deepEqual(await budget(db, f.month), [0,0]);
  await db`UPDATE series_insight_budgets SET limit_micros=950 WHERE month=${f.month}`;
  await rollover();
  assert.deepEqual(await budget(db, f.past), [0,0]);
  assert.deepEqual(await budget(db, f.month), [950,0]);
  await lease(db, a);
  await send(db, a);
  await finish(db, a, 'unknown', null);
  await assert.rejects(db`UPDATE series_insight_attempts SET month=${f.past} WHERE id=${a}`, constraint);
  await finish(db, b, 'cancelled', 0);
  assert.deepEqual(await budget(db, f.month), [450,0]);
  await db`INSERT INTO series_insight_settlements
    (attempt_id,action,basis,amount_micros,decided_by,reason_code)
    VALUES (${a},'resolve','no_delivery',0,${f.admin},'no_dispatch')`;
  assert.deepEqual(await budget(db, f.month), [0,0]);
}));

test('stale responses cannot replace a reading and cleanup keeps spending', () => isolated(async db => {
  const f = await setup(db);
  await db`UPDATE series_insight_controls SET enabled=true`;
  const { attempts: [id], member, batch } = await reserve(db, f, [500]);
  const publish = (attempt, payload = { answer: { status: 'hold' }, citations: [] }) =>
    db`INSERT INTO series_insight_readings(artifact_id,game_title_id,scope_key,member_id,attempt_id,reading)
      VALUES (${f.artifact},${f.title},'overall',${member},${attempt},${JSON.stringify(payload)}::jsonb)
      ON CONFLICT (artifact_id,scope_key,member_id) DO UPDATE SET
        attempt_id=EXCLUDED.attempt_id,reading=EXCLUDED.reading`;
  await assert.rejects(publish(id), constraint);
  await lease(db, id);
  await db`UPDATE series_insight_controls SET enabled=false`;
  await assert.rejects(send(db, id), constraint);
  await db`UPDATE series_insight_controls SET enabled=true`;
  await send(db, id);
  await finish(db, id, 'succeeded', 250);
  await assert.rejects(publish(id, { answer: {}, citations: [], privateInput: {} }), constraint);
  await publish(id);
  await db`UPDATE series_insight_batches SET status='succeeded',finished_at=now() WHERE id=${batch}`;
  const replacement = await reserve(db, f, [500], { member });
  const retry = replacement.attempts[0];
  await lease(db, retry);
  await send(db, retry);
  await db`UPDATE series_analysis_title_states SET current_artifact_id=NULL WHERE game_title_id=${f.title}`;
  await finish(db, retry, 'succeeded', 100);
  await assert.rejects(publish(retry), constraint);
  const [original] = await db`SELECT attempt_id FROM series_insight_readings`;
  assert.equal(original.attempt_id, id);
  await db`DELETE FROM series_analysis_artifacts WHERE id=${f.artifact}`;
  assert.equal((await db`SELECT * FROM series_insight_readings`).length, 0);
  assert.deepEqual(await budget(db, f.month), [0,350]);
}));
