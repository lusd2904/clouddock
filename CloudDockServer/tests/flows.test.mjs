import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  isValidCron,
  matchesCron,
  matchesMessageTrigger,
  normalizeFlowInput,
  parseCronExpression,
  renderTemplateString,
  renderTemplateValue
} from '../src/flows.mjs';

describe('Cron parser & matcher', () => {
  it('validates 5-field cron expressions and rejects malformed ones', () => {
    assert.equal(isValidCron('*/5 * * * *'), true);
    assert.equal(isValidCron('30 8 * * 1-5'), true);
    assert.equal(isValidCron('0 0 1,15 * 7'), true);

    assert.equal(isValidCron('* * * *'), false);
    assert.equal(isValidCron('60 * * * *'), false);
    assert.equal(isValidCron('* 24 * * *'), false);
    assert.equal(isValidCron('*/0 * * * *'), false);
    assert.equal(isValidCron('10-5 * * * *'), false);
  });

  it('matches dates with Sunday=0/7 and Vixie OR semantics', () => {
    // 2027-01-03 08:30 local time is a Sunday (day=0)
    const sundayMorning = new Date(2027, 0, 3, 8, 30, 0);
    assert.equal(matchesCron('30 8 * * 0', sundayMorning), true);
    assert.equal(matchesCron('30 8 * * 7', sundayMorning), true);
    assert.equal(matchesCron('30 8 * * 1-5', sundayMorning), false);

    // When both dom and dow are restricted, matching either satisfies Vixie Cron
    assert.equal(matchesCron('30 8 3 * 1', sundayMorning), true);
    assert.equal(matchesCron('30 8 15 * 0', sundayMorning), true);
    assert.equal(matchesCron('30 8 15 * 1', sundayMorning), false);

    const parsed = parseCronExpression('0/15 * * * *');
    assert.deepEqual([...parsed.minutes].sort((a, b) => a - b), [0, 15, 30, 45]);
  });
});

describe('Template renderer', () => {
  it('renders nested object and array expressions safely', () => {
    const ctx = {
      title: 'CPU Alert',
      items: [{ host: 'node-1', pct: 95 }],
      prev: { summary: 'High load' }
    };
    assert.equal(
      renderTemplateString('[{{title}}] {{items.0.host}}={{items.0.pct}}% ({{prev.summary}})', ctx),
      '[CPU Alert] node-1=95% (High load)'
    );
    assert.deepEqual(
      renderTemplateValue({ a: '{{title}}', b: ['{{prev.summary}}', 42] }, ctx),
      { a: 'CPU Alert', b: ['High load', 42] }
    );
  });

  it('blocks prototype traversal paths', () => {
    const ctx = { title: 'safe' };
    assert.equal(renderTemplateString('{{__proto__.polluted}}{{constructor.name}}', ctx), '');
  });
});

describe('Message trigger matching', () => {
  const sampleMsg = {
    group: 'Ops',
    level: 'critical',
    title: 'Database Disk Full',
    body: 'Primary volume reached 96% utilization'
  };

  it('matches group, level, keyword, and regex filters', () => {
    assert.equal(matchesMessageTrigger({ group: 'ops', level: ['warn', 'critical'], keyword: 'disk' }, sampleMsg), true);
    assert.equal(matchesMessageTrigger({ group: 'finance' }, sampleMsg), false);
    assert.equal(matchesMessageTrigger({ level: 'info' }, sampleMsg), false);
    assert.equal(matchesMessageTrigger({ keywords: ['redis', '96%'] }, sampleMsg), true);
    assert.equal(matchesMessageTrigger({ regex: '9[0-9]%' }, sampleMsg), true);
    assert.equal(matchesMessageTrigger({ regex: 'a'.repeat(201) }, sampleMsg), false);
  });
});

describe('Flow input normalization', () => {
  it('normalizes valid flows and rejects invalid definitions', () => {
    const flow = normalizeFlowInput({
      name: 'Morning Digest',
      triggerType: 'cron',
      triggerConfig: { cron: '0 8 * * 1-5' },
      actions: [{ type: 'send_notify', title: 'Hi', body: 'Ready' }]
    });
    assert.equal(flow.name, 'Morning Digest');
    assert.equal(flow.triggerType, 'cron');
    assert.equal(flow.actions.length, 1);

    assert.throws(
      () => normalizeFlowInput({ name: 'Bad', triggerType: 'unknown', actions: [{ type: 'send_notify' }] }),
      err => err.statusCode === 400
    );
    assert.throws(
      () => normalizeFlowInput({ name: 'Bad Cron', triggerType: 'cron', triggerConfig: { cron: 'bad' }, actions: [{ type: 'send_notify' }] }),
      err => err.statusCode === 400
    );
    assert.throws(
      () => normalizeFlowInput({ name: 'No Actions', triggerType: 'manual', actions: [] }),
      err => err.statusCode === 400
    );
  });
});
