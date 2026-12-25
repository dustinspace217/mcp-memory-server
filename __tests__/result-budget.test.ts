/**
 * Tests for result-budget.ts: the shape and size of a search_nodes result.
 *
 * Pure (Pool 1): no DB, no model. The same behaviour through the real tool is
 * covered by the (h) cases in mcp-server-harness.test.ts.
 */

import { describe, it, expect } from 'vitest';
import { shapeSearchResult, rankObservations } from '../result-budget.js';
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
		const ranked = rankObservations([older, word, far, newer, near, phrase, typed], 'red fox', 'decision', hits);
		expect(ranked.map(r => r.o)).toEqual([typed, phrase, near, far, word, newer, older]);
		expect(ranked.map(r => r.direct)).toEqual([true, true, true, true, false, false, false]);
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
			'2026-01-09 [status] the summary',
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
