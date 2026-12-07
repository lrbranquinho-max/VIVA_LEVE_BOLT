const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const {PGlite} = require('@electric-sql/pglite');

test('Pausa comercial impede novas vendas e preserva atualizações e reativação', async () => {
  const db = new PGlite();
  const tables = ['pedidos', 'planos_marmitas', 'premium_checkouts'];
  try {
    await db.exec('create role anon; create role authenticated; create role service_role;');
    for(const t of tables) await db.exec('create table '+t+'(id int); insert into '+t+' values(1)');
    await db.exec(fs.readFileSync('supabase/migrations/20261207124336_suspensao_comercial_reversivel.sql','utf8'));
    await db.exec('insert into pedidos values (2); update private.pausa_comercial set ativa=true');
    for(const t of tables) {
      await assert.rejects(db.exec('insert into '+t+' values(3)'), /suspensas/);
      await db.exec('update '+t+' set id=4 where id=1');
      assert.equal((await db.query('select id from '+t+' where id=4')).rows.length,1);
    }
    await db.exec('update private.pausa_comercial set ativa=false; insert into pedidos values(5)');
  } finally { await db.close(); }
});
