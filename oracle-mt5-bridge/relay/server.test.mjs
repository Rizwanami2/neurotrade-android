import test from 'node:test';
import assert from 'node:assert/strict';
import { createBridgeServer } from './server.mjs';

test('MT5 Relay enforces secret auth, validates order bounds, and completes poll/ack lifecycle', async () => {
  const secret = 'test-bridge-secret-1234';
  const srv = createBridgeServer({ secret, maxLotGold: 0.05, maxLotBtc: 0.10, maxOpenPositions: 2 });
  await new Promise(resolve => srv.listen(0, '127.0.0.1', resolve));
  const { port } = srv.address();
  const base = `http://127.0.0.1:${port}`;

  try {
    const hRes = await fetch(`${base}/health`);
    const hJson = await hRes.json();
    assert.equal(hRes.status, 200);
    assert.equal(hJson.ok, true);
    assert.equal(hJson.eaOnline, false);

    // Reject missing/invalid secret
    const unauth = await fetch(`${base}/api/state`);
    assert.equal(unauth.status, 401);

    // EA heartbeat updates quotes, balance & positions
    const poll1 = await fetch(`${base}/ea/poll`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Bridge-Secret': secret },
      body: JSON.stringify({
        login: '5012345',
        server: 'MTrading-Demo',
        isDemo: true,
        balance: 1500,
        equity: 1512.5,
        freeMargin: 1450,
        margin: 62.5,
        profit: 12.5,
        currency: 'USD',
        goldSym: 'XAUUSD',
        btcSym: 'BTCUSD',
        positions: [{ ticket: 7001, symbol: 'XAUUSD', side: 'LONG', lots: 0.02, entryPrice: 3650, currentPrice: 3656.25, sl: 3640, tp: 3670, profit: 12.5 }],
        closedDeals: [{ dealTicket: 9001, positionId: 7000, symbol: 'BTCUSD', side: 'LONG', lots: 0.02, entryPrice: 59000, exitPrice: 59500, profit: 10.0, swap: 0, commission: -0.2, netProfit: 9.8, closeTime: 1795900000, brokerTime: '2026-11-30 12:30', reason: 'MT5_TP', comment: 'NeuroAuto' }],
        quotes: { XAUUSD: { bid: 3656.25, ask: 3656.55, digits: 2 }, BTCUSD: { bid: 59300, ask: 59320, digits: 1 } }
      })
    });
    assert.equal(poll1.status, 200);
    assert.deepEqual((await poll1.json()).commands, []);

    const stRes = await fetch(`${base}/api/state`, { headers: { Authorization: `Bearer ${secret}` } });
    const st = await stRes.json();
    assert.equal(st.eaOnline, true);
    assert.equal(st.ea.balance, 1500);
    assert.equal(st.ea.goldSym, 'XAUUSD');
    assert.equal(st.ea.quotes.XAUUSD.bid, 3656.25);
    assert.equal(st.ea.closedDeals.length, 1);
    assert.equal(st.ea.closedDeals[0].dealTicket, 9001);
    assert.equal(st.ea.closedDeals[0].netProfit, 9.8);

    // Reject oversized gold lot (> maxLotGold 0.05)
    const tooBig = await fetch(`${base}/api/command`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${secret}` },
      body: JSON.stringify({ action: 'BUY', symbol: 'XAUUSD', volume: 0.25, sl: 3645, tp: 3675 })
    });
    assert.equal(tooBig.status, 400);

    // Reject negative SL/TP values
    const negSl = await fetch(`${base}/api/command`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${secret}` },
      body: JSON.stringify({ action: 'BUY', symbol: 'XAUUSD', volume: 0.02, sl: -10, tp: 3675 })
    });
    assert.equal(negSl.status, 400);

    // Enqueue valid BUY command (with 3-digit price precision) and verify burst position cap includes queued buys
    const buyRes = await fetch(`${base}/api/command`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${secret}` },
      body: JSON.stringify({ action: 'BUY', symbol: 'XAUUSD', volume: 0.03, sl: 3645.125, tp: 3675.5 })
    });
    const buyJson = await buyRes.json();
    assert.equal(buyRes.status, 200);
    assert.equal(buyJson.cmd.action, 'BUY');
    assert.equal(buyJson.cmd.sl, 3645.125);

    const burstCapRes = await fetch(`${base}/api/command`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${secret}` },
      body: JSON.stringify({ action: 'BUY', symbol: 'BTCUSD', volume: 0.02, sl: 58000, tp: 61000 })
    });
    assert.equal(burstCapRes.status, 400);

    const poll2 = await fetch(`${base}/ea/poll`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Bridge-Secret': secret },
      body: JSON.stringify({})
    });
    const p2Json = await poll2.json();
    assert.equal(p2Json.commands.length, 1);
    assert.equal(p2Json.commands[0].cmdId, buyJson.cmd.cmdId);

    const ackRes = await fetch(`${base}/ea/ack`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Bridge-Secret': secret },
      body: JSON.stringify({ cmdId: buyJson.cmd.cmdId, status: 'FILLED', ticket: 7002, fillPrice: 3656.55, message: 'done' })
    });
    assert.equal(ackRes.status, 200);

    const st2 = await (await fetch(`${base}/api/state`, { headers: { Authorization: `Bearer ${secret}` } })).json();
    assert.equal(st2.recentAcks[0].ticket, 7002);
    assert.equal(st2.pendingCount, 0);
  } finally {
    await new Promise(resolve => srv.close(resolve));
  }
});
