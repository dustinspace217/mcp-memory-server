/**
 * Tests for result-budget.ts: the shape and size of a search_nodes result.
 *
 * Pure (Pool 1): no DB, no model. The same behaviour through the real tool is
 * covered by the (h) cases in mcp-server-harness.test.ts.
 */

import { describe, it, expect } from 'vitest';
import { shapeSearchResult, shapeOpenedNodes, rankObservations } from '../result-budget.js';
import type { Entity, Observation, PaginatedKnowledgeGraph } from '../types.js';

const NO_HITS = new Map<string, number>();

/** Builds an observation; a higher `day` is newer. */
function obs(content: string, day = 1, memoryType: string | null = null, summary?: string): Observation {
	return {
		content, memoryType, importance: 3, contextLayer: null, sourceInstance: 'test',
		createdAt: `2026-01-${String(day).padStart(2, '0')}T00:00:00.000Z`,
		...(summary !== undefined ? { summary } : {}),
	};
}

function entity(name: string, observations: Observation[]): Entity {
	return { name, entityType: 'note', observations, project: null, updatedAt: 'u', createdAt: 'c' };
}

function page(entities: Entity[], relations: PaginatedKnowledgeGraph['relations'] = []): PaginatedKnowledgeGraph {
	return { entities, relations, nextCursor: 'next', totalCount: 7 };
}

/** `count` observations of about 200 characters that match no query used here. */
function filler(count: number, tag: string): Observation[] {
	return Array.from({ length: count }, (_, i) => obs(`${tag}-${i} ${'x'.repeat(190)}`, 1 + (i % 28)));
}

describe('rankObservations', () => {
	it('orders by type, whole query, semantic rank, word count, then newest', () => {
		const typed = obs('typed', 1, 'decision');
		const phrase = obs('the RED fox ran', 1);
		const near = obs('near', 1);
		const far = obs('far', 1);
		const word = obs('one fox', 1);
		const newer = obs('newer', 9);
		const older = obs('older', 2);
		const hits = new Map([['near', 0], ['far', 5]]);
		const every = obs('a fox, all red', 1);
		const ranked = rankObservations('e', [older, word, far, newer, near, every, phrase, typed], 'red fox', 'decision', hits);
		expect(ranked.map(r => r.o)).toEqual([typed, phrase, every, near, far, word, newer, older]);
		expect(ranked.map(r => r.direct)).toEqual([true, true, true, true, true, false, false, false]);
	});

	it('finds every query word whatever its accents, punctuation or case', () => {
		const row = obs('Voil\u00e0: the proven\u00e7al side-door', 1);
		for (const query of ['voila', 'side door', 'PROVENCAL voila']) {
			expect(rankObservations('e', [obs('newer', 9), row], query, undefined, NO_HITS)[0]).toMatchObject({ o: row, direct: true });
		}
		// A word that is missing, and a query with no words at all, match nothing.
		for (const query of ['voila window', '--']) {
			expect(rankObservations('e', [row], query, undefined, NO_HITS)[0].direct).toBe(false);
		}
	});

	it('does not ask a row to repeat words that are in the name of its entity', () => {
		const dated = obs('[2026-01-05] what happened', 1);
		const other = obs('[2026-01-06] what happened', 2);
		const hits = new Map([[other.content, 0]]);
		const ranked = rankObservations('session-narratives', [other, dated], 'session-narratives 2026-01-05', undefined, hits);
		expect(ranked[0].o).toBe(dated);
	});

	it('shows the newest rows first when the query only names the entity', () => {
		// A search for "x-continuity-thread" asks where things stand now. Closeness to a
		// name, or repeating it, says nothing about that and once put row 250 of 266 first.
		const near = obs('close to the name', 2);
		const says = obs('the hub-thread began here', 1);
		const newest = obs('current state', 9);
		const decision = obs('decided', 5, 'decision');
		const hits = new Map([[near.content, 0]]);
		for (const query of ['hub-thread', 'Hub Thread', 'hub']) {
			const ranked = rankObservations('hub-thread', [near, says, newest, decision], query, undefined, hits);
			expect(ranked.map(r => r.o), query).toEqual([newest, decision, near, says]);
			expect(ranked.every(r => r.direct && !r.matched), query).toBe(true);
		}
		expect(rankObservations('hub-thread', [near, says, newest, decision], 'hub-thread', 'decision', hits).map(r => r.o))
			.toEqual([decision, newest, near, says]);
		// The store finds an entity by its name however it is spelled, so this has to as well.
		expect(rankObservations('hub-thread', [near, says, newest, obs('hubthread, in one word', 3)], 'hubthread', undefined, hits)[0].o).toBe(newest);
		// One word more is a question about a topic, so the match comes first again.
		expect(rankObservations('hub-thread', [newest, says], 'hub-thread began', undefined, NO_HITS)[0].o).toBe(says);
	});

	it('treats the rows of an entity found by part of its name as direct', () => {
		const rows = [obs('plain', 1)];
		expect(rankObservations('mcp-memory-server', rows, 'Memory Server', undefined, NO_HITS)[0].direct).toBe(true);
		expect(rankObservations('mcp-memory-server', rows, 'memory leak', undefined, NO_HITS)[0].direct).toBe(false);
	});

	it('puts a row of unknown age after the dated ones', () => {
		const undated = { ...obs('undated'), createdAt: 'unknown' };
		const ranked = rankObservations('e', [undated, obs('old', 1), obs('new', 2)], 'q', undefined, NO_HITS);
		expect(ranked.map(r => r.o.content)).toEqual(['new', 'old', 'undated']);
	});
});

describe('shapeSearchResult', () => {
	it('adds nothing when no entity has more than three observations', () => {
		const r = page([entity('a', [obs('one'), obs('two'), obs('three')]), entity('b', [])]);
		const out = shapeSearchResult(r, 'three', undefined, NO_HITS);
		expect(out).toEqual({ ...r, entities: [entity('a', [obs('three'), obs('one'), obs('two')]), entity('b', [])] });
	});

	it('shows three in full (matches first), hints for the ten newest others, and counts the rest by type', () => {
		// Days 1..20, oldest first. Day 2 matches the query, so it must be shown despite its age.
		const rows = Array.from({ length: 20 }, (_, i) => {
			const day = i + 1;
			return obs(day === 2 ? 'the needle row' : `row ${day}`, day, day % 2 === 0 ? 'decision' : null);
		});
		const out = shapeSearchResult(page([entity('hub', rows)]), 'needle', undefined, NO_HITS).entities[0];
		expect(out.observations.map(o => o.content)).toEqual(['the needle row', 'row 20', 'row 19']);
		expect(out.observationCount).toBe(20);
		expect(out.unshownHints).toHaveLength(10);
		expect(out.unshownHints![0]).toBe('2026-01-18 [decision] row 18');
		expect(out.unshownHints![9]).toBe('2026-01-09 [unclassified] row 9');
		// Left over: days 1 and 3 to 8, that is 4, 6, 8 typed and 1, 3, 5, 7 untyped.
		expect(out.unshownCounts).toEqual({ decision: 3, unclassified: 4 });
	});

	it('writes each hint on one line, from the summary when there is one and else the first 100 characters', () => {
		const rows = [
			obs('needle a'), obs('needle b'), obs('needle c'),
			obs('long text', 9, 'status', 'the summary'),
			obs(`first\nsecond ${'y'.repeat(200)}`, 8, 'fact'),
		];
		const out = shapeSearchResult(page([entity('e', rows)]), 'needle', undefined, NO_HITS).entities[0];
		expect(out.unshownHints).toEqual([
			'2026-01-09 [status] summary: the summary',
			`2026-01-08 [fact] first second ${'y'.repeat(87)}...`,
		]);
		expect(out).not.toHaveProperty('unshownCounts');
	});

	it('does not return the summary field on observations shown in full', () => {
		const out = shapeSearchResult(page([entity('e', [obs('text', 1, null, 'short')])]), 'q', undefined, NO_HITS);
		expect(out.entities[0].observations[0]).toEqual(obs('text'));
	});

	it('stays within the budget, and every observation is still shown, hinted or counted', () => {
		const r = page(Array.from({ length: 12 }, (_, i) => entity(`e${i}`, filler(50, `e${i}`))));
		const before = JSON.stringify(r);
		const out = shapeSearchResult(r, 'q', undefined, NO_HITS, 10_000);
		expect(JSON.stringify(out).length).toBeLessThanOrEqual(10_000);
		expect(out.entities).toHaveLength(12);
		expect(out.nextCursor).toBe('next');
		expect(out.totalCount).toBe(7);
		for (const e of out.entities) {
			const counted = Object.values(e.unshownCounts ?? {}).reduce((s, n) => s + n, 0);
			expect(e.observations.length + (e.unshownHints?.length ?? 0) + counted).toBe(50);
			expect(e.observationCount).toBe(50);
		}
		// Both kinds of detail got space; neither used it all.
		expect(out.entities.some(e => e.observations.length > 0)).toBe(true);
		expect(out.entities.some(e => (e.unshownHints?.length ?? 0) > 0)).toBe(true);
		expect(JSON.stringify(r)).toBe(before); // input untouched
	});

	it('spends the full-text space on direct matches before filler from earlier entities', () => {
		const other = Array.from({ length: 10 }, (_, i) => entity(`o${i}`, filler(5, `o${i}`)));
		const hub = entity('hub', [...filler(5, 'h'), ...['1', '2', '3'].map(n => obs(`needle ${n} ${'y'.repeat(190)}`))]);
		const out = shapeSearchResult(page([...other, hub]), 'needle', undefined, NO_HITS, 9_000);
		expect(out.entities[10].observations.map(o => o.content.slice(0, 8))).toEqual(['needle 1', 'needle 2', 'needle 3']);
		// Positive control: the budget was tight enough to cost the others something.
		expect(out.entities.slice(0, 10).some(e => e.observations.length < 3)).toBe(true);
	});

	it('gives the entity named in the query its text, even when others mention the name', () => {
		const others = Array.from({ length: 20 }, (_, i) => entity(`o${i}`, [1, 2, 3, 4].map(n => obs(`about side-door ${n} ${'y'.repeat(300)}`))));
		const own = entity('Side-Door', [1, 2, 3, 4].map(n => obs(`plain ${n} ${'x'.repeat(300)}`, n)));
		for (const query of ['side-door', 'Side Door', 'sidedoor', 'why is the side-door stuck']) {
			const out = shapeSearchResult(page([...others, own]), query, undefined, NO_HITS, 12_000);
			expect(out.entities[20].observations[0]?.content.slice(0, 7), query).toBe('plain 4');
		}
		// Positive control: there was not room for everyone. A name inside another word is not named.
		const out = shapeSearchResult(page([...others, own]), 'inside-doors', undefined, NO_HITS, 12_000);
		expect(out.entities[20].observations).toHaveLength(0);
	});

	it('marks hints that are a summary or have an end date', () => {
		const rows = [
			obs('needle a'), obs('needle b'), obs('needle c'),
			obs('long text', 9, 'status', 'the summary'),
			{ ...obs('was true', 8, 'fact'), validUntil: '2026-02-03T00:00:00.000Z' },
		];
		const out = shapeSearchResult(page([entity('e', rows)]), 'needle', undefined, NO_HITS).entities[0];
		expect(out.unshownHints).toEqual([
			'2026-01-09 [status] summary: the summary',
			'2026-01-08 [fact] (until 2026-02-03) was true',
		]);
	});

	it('hints at the matches that did not fit before newer rows, and counts them', () => {
		// Days 1 to 5 match, 6 to 20 do not. Three matches are shown; two are left.
		const rows = Array.from({ length: 20 }, (_, i) => obs(`${i < 5 ? 'needle' : 'other'} ${i + 1}`, i + 1));
		const out = shapeSearchResult(page([entity('hub', rows)]), 'needle', undefined, NO_HITS).entities[0];
		expect(out.observations.map(o => o.content)).toEqual(['needle 5', 'needle 4', 'needle 3']);
		expect(out.unshownHints!.map(h => h.slice(-8).trim())).toEqual([
			'needle 2', 'needle 1', 'other 20', 'other 19', 'other 18', 'other 17', 'other 16', 'other 15', 'other 14', 'other 13']);
		expect(out.unshownMatches).toBe(2);
	});

	it('counts as matches only rows that match the query, not every row of the requested type', () => {
		const rows = [
			obs('needle', 1, 'procedure'),
			...Array.from({ length: 6 }, (_, i) => obs(`step ${i + 1}`, i + 2, 'procedure')),
			obs('needle of another type', 28, 'fact'),
		];
		const out = shapeSearchResult(page([entity('hub', rows)]), 'needle', 'procedure', NO_HITS).entities[0];
		expect(out.observations.map(o => o.content)).toEqual(['needle', 'step 6', 'step 5']);
		// Rows of the requested type get their hints before newer rows of other types, and a
		// match of another type is not what was asked for, so it is not counted.
		expect(out.unshownHints!.map(h => h.split('] ')[1])).toEqual(['step 4', 'step 3', 'step 2', 'step 1', 'needle of another type']);
		expect(out).not.toHaveProperty('unshownMatches');
	});

	it('does not count the rows of an entity found only by its name as matches', () => {
		const rows = [1, 2, 3, 4].map(n => obs(`plain ${n}`, n));
		const out = shapeSearchResult(page([entity('hub', rows)]), 'hub', undefined, NO_HITS).entities[0];
		expect(out.unshownHints).toEqual(['2026-01-01 [unclassified] plain 1']);
		expect(out).not.toHaveProperty('unshownMatches');
	});

	it('never cuts a character in half', () => {
		const rows = [obs('needle a', 9), obs('needle b', 9), obs('needle c', 9), obs(`${'y'.repeat(99)}\u{1F600} tail`)];
		const out = shapeSearchResult(page([entity('e', rows)]), 'needle', undefined, NO_HITS).entities[0];
		expect(out.unshownHints).toEqual([`2026-01-01 [unclassified] ${'y'.repeat(99)}...`]);
	});

	it('counts types whose name is also a built-in property', () => {
		const rows = [obs('a', 9), obs('b', 9), obs('c', 9), ...Array.from({ length: 12 }, (_, i) => obs(`r${i}`, 1, 'constructor'))];
		const out = shapeSearchResult(page([entity('e', rows)]), 'q', undefined, NO_HITS).entities[0];
		expect(JSON.parse(JSON.stringify(out.unshownCounts))).toEqual({ constructor: 2 });
	});

	it('keeps SUPERSEDES relations when it trims', () => {
		const rel = (to: string, relationType: string) => ({ from: 'a', to, relationType, createdAt: 'c', supersededAt: '' });
		const relations = [...Array.from({ length: 200 }, (_, i) => rel(`b${i}`, 'relates_to')), rel('old', 'SUPERSEDES')];
		const out = shapeSearchResult(page([entity('a', [])], relations as PaginatedKnowledgeGraph['relations']), 'q', undefined, NO_HITS, 10_000);
		expect(out.relations[0].to).toBe('old');
		expect(out.relations[1].to).toBe('b0');
	});

	it('trims relations only past their share, and says so', () => {
		const relations = Array.from({ length: 200 }, (_, i) => ({
			from: 'a', to: `b${i}`, relationType: 'relates_to', createdAt: 'c', supersededAt: '',
		})) as PaginatedKnowledgeGraph['relations'];
		const out = shapeSearchResult(page([entity('a', filler(3, 'a'))], relations), 'q', undefined, NO_HITS, 10_000);
		expect(JSON.stringify(out.relations).length).toBeLessThanOrEqual(2_502);
		expect(out.relations.length + out.relationsOmitted!).toBe(200);
		const few = shapeSearchResult(page([entity('a', filler(3, 'a'))], relations.slice(0, 5)), 'q', undefined, NO_HITS, 10_000);
		expect(few.relations).toHaveLength(5);
		expect(few).not.toHaveProperty('relationsOmitted');
	});
});

describe('shapeOpenedNodes', () => {
	const graph = (entities: Entity[], relations: PaginatedKnowledgeGraph['relations'] = []) => ({ entities, relations });
	/** Opens one entity page by page and returns what each page showed. Bounded, so a cursor that never ends fails. */
	const readAll = (e: Entity, budget: number) => {
		const pages: string[][] = [];
		let cursor: string | undefined;
		for (let i = 0; i < 100; i++) {
			const out = shapeOpenedNodes(graph([e]), cursor, budget);
			expect(JSON.stringify(out).length).toBeLessThanOrEqual(budget);
			pages.push(out.entities[0].observations.map(o => o.content));
			cursor = out.entities[0].nextCursor;
			if (!cursor) return pages;
		}
		throw new Error('the cursor never ended');
	};

	it('returns a small entity whole, newest first, without extra fields', () => {
		const out = shapeOpenedNodes(graph([entity('e', [obs('old', 1), obs('new', 9), obs('mid', 5)])]));
		expect(out.entities[0].observations.map(o => o.content)).toEqual(['new', 'mid', 'old']);
		expect(out.entities[0]).not.toHaveProperty('observationCount');
		expect(out.entities[0]).not.toHaveProperty('nextCursor');
		expect(out).not.toHaveProperty('relationsOmitted');
	});

	it('pages through a large entity so that every observation is shown exactly once', () => {
		// 28 dates for 200 rows, so many share a date and pages end in the middle of one.
		const rows = filler(200, 'r');
		const pages = readAll(entity('big', rows), 5_000);
		expect(pages.length).toBeGreaterThan(5);
		expect(pages.every(p => p.length > 0)).toBe(true);
		const seen = pages.flat();
		expect(seen).toHaveLength(200);
		expect(new Set(seen)).toEqual(new Set(rows.map(r => r.content)));
		const first = shapeOpenedNodes(graph([entity('big', rows)]), undefined, 5_000).entities[0];
		expect(first.observationCount).toBe(200);
		expect(first.observations[0].createdAt).toBe('2026-01-28T00:00:00.000Z');
	});

	it('continues at the right place after rows were replaced in between', () => {
		// The weekly cleanup retires rows it has read and writes newer ones in their place.
		const rows = filler(60, 'r');
		const first = shapeOpenedNodes(graph([entity('e', rows)]), undefined, 5_000).entities[0];
		const read = new Set(first.observations.map(o => o.content));
		const changed = [...rows.filter(r => !read.has(r.content)), obs('replacement', 28)];
		const seen: string[] = [];
		let cursor = first.nextCursor;
		for (let i = 0; i < 100 && cursor; i++) {
			const page = shapeOpenedNodes(graph([entity('e', changed)]), cursor, 5_000).entities[0];
			seen.push(...page.observations.map(o => o.content));
			cursor = page.nextCursor;
		}
		for (const r of rows.filter(r => !read.has(r.content))) expect(seen).toContain(r.content);
	});

	it('shows a row that is larger than the budget instead of ending before it', () => {
		const rows = [obs('new', 9), obs('y'.repeat(9_000), 5), obs('old', 1)];
		const e = entity('e', rows);
		const seen: string[] = [];
		let cursor: string | undefined;
		for (let i = 0; i < 10; i++) {
			const page = shapeOpenedNodes(graph([e]), cursor, 5_000).entities[0];
			seen.push(...page.observations.map(o => o.content));
			cursor = page.nextCursor;
			if (!cursor) break;
		}
		expect(seen).toEqual(rows.map(r => r.content));
	});

	it('shares the space between several entities and says which are not complete', () => {
		const out = shapeOpenedNodes(graph([entity('big', filler(100, 'b')), entity('small', [obs('one', 1)])]), undefined, 5_000);
		expect(out.entities[1].observations.map(o => o.content)).toEqual(['one']);
		expect(out.entities[1]).not.toHaveProperty('nextCursor');
		expect(out.entities[0].observations.length).toBeGreaterThan(5);
		expect(out.entities[0].nextCursor).toBeDefined();
	});

	it('gives a cursor to an entity whose first row did not fit, so that no cursor always means done', () => {
		const many = Array.from({ length: 12 }, (_, i) => entity(`e${i}`, [obs(`${i} ${'x'.repeat(900)}`, 1)]));
		const out = shapeOpenedNodes(graph(many), undefined, 8_000);
		const empty = out.entities.filter(e => e.observations.length === 0);
		expect(empty.length).toBeGreaterThan(0);
		for (const e of out.entities) expect(e.nextCursor === undefined, e.name).toBe(e.observations.length === 1);
		const i = many.findIndex(e => e.name === empty[0].name);
		expect(shapeOpenedNodes(graph([many[i]]), empty[0].nextCursor, 8_000).entities[0].observations).toHaveLength(1);
	});

	it('pages through dates in any form that old data may hold', () => {
		const odd = ['2026-01-01T00:00:00+00:00', '01/02/2026', '', '2026-01-03'];
		const rows = odd.flatMap(createdAt => Array.from({ length: 10 }, (_, i) => ({ ...obs(`${createdAt} ${i} ${'x'.repeat(190)}`), createdAt })));
		const e = entity('e', rows);
		let cursor: string | undefined;
		const seen: string[] = [];
		for (let i = 0; i < 40; i++) {
			const page = shapeOpenedNodes(graph([e]), cursor, 3_000).entities[0];
			seen.push(...page.observations.map(o => o.content));
			cursor = page.nextCursor;
			if (!cursor) break;
			expect(cursor.length).toBeLessThanOrEqual(100); // the tool accepts no longer one
		}
		expect(seen).toHaveLength(40);
		expect(new Set(seen).size).toBe(40);
	});

	it('refuses the cursor of another entity instead of skipping its newer rows', () => {
		const { nextCursor } = shapeOpenedNodes(graph([entity('one', filler(60, 'a'))]), undefined, 5_000).entities[0];
		expect(() => shapeOpenedNodes(graph([entity('two', filler(60, 'b'))]), nextCursor, 5_000)).toThrow(/another entity/);
		// The mark alone is not a cursor either: it would read as "after every row".
		expect(() => shapeOpenedNodes(graph([entity('one', filler(60, 'a'))]), nextCursor!.slice(-6), 5_000)).toThrow();
	});

	it('refuses a cursor when the date asked about has changed', () => {
		// Without this, leaving asOf out on page two would mix a past state with today's.
		const e = entity('one', filler(60, 'a'));
		const { nextCursor } = shapeOpenedNodes(graph([e]), undefined, 5_000, '2026-01-01T00:00:00Z').entities[0];
		expect(() => shapeOpenedNodes(graph([e]), nextCursor, 5_000)).toThrow(/asOf/);
		expect(shapeOpenedNodes(graph([e]), nextCursor, 5_000, '2026-01-01T00:00:00Z').entities[0].observations.length).toBeGreaterThan(0);
	});

	it('says so when the names alone fill the answer', () => {
		const many = Array.from({ length: 40 }, (_, i) => entity(`${i} ${'n'.repeat(200)}`, [obs('one', 1)]));
		expect(() => shapeOpenedNodes(graph(many), undefined, 5_000)).toThrow(/fewer/);
		// Entities without observations need no room for a count or a cursor.
		const bare = Array.from({ length: 18 }, (_, i) => entity(`${i} ${'n'.repeat(170)}`, []));
		expect(shapeOpenedNodes(graph(bare), undefined, 5_000).entities).toHaveLength(18);
	});

	it('puts rows without a date last and can page past them', () => {
		const undated = Array.from({ length: 40 }, (_, i) => ({ ...obs(`u${i} ${'x'.repeat(190)}`), createdAt: 'unknown' }));
		const pages = readAll(entity('e', [...undated, obs('dated', 1)]), 5_000);
		expect(pages[0][0]).toBe('dated');
		expect(new Set(pages.flat()).size).toBe(41);
	});

	it('trims relations past their share, and leaves them out of later pages', () => {
		const relations = Array.from({ length: 200 }, (_, i) => ({
			from: 'e', to: `b${i}`, relationType: 'relates_to', createdAt: 'c', supersededAt: '',
		})) as PaginatedKnowledgeGraph['relations'];
		const e = entity('e', filler(100, 'r'));
		const first = shapeOpenedNodes(graph([e], relations), undefined, 10_000);
		expect(first.relations.length).toBeGreaterThan(5);
		expect(first.relations.length + first.relationsOmitted!).toBe(200);
		const second = shapeOpenedNodes(graph([e], relations), first.entities[0].nextCursor, 10_000);
		expect(second.relations).toEqual([]);
		expect(second.relationsOmitted).toBe(200);
	});
});
