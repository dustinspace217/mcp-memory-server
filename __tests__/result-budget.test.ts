/**
 * Tests for result-budget.ts: trimming an oversized search_nodes result.
 *
 * Pure (Pool 1): no DB, no model. The same behaviour through the real tool is
 * covered by case (h) in mcp-server-harness.test.ts.
 */

import { describe, it, expect } from 'vitest';
import { fitSearchResult, rankObservations } from '../result-budget.js';
import type { Entity, Observation, PaginatedKnowledgeGraph } from '../types.js';

const NO_HITS = new Map<string, number>();

/** Builds an observation; a higher `day` is newer. */
function obs(content: string, day = 1, memoryType: string | null = null): Observation {
	return {
		content, memoryType, importance: 3, contextLayer: null, sourceInstance: 'test',
		createdAt: `2026-01-${String(day).padStart(2, '0')}T00:00:00.000Z`,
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

describe('fitSearchResult', () => {
	it('returns the very same object when the result fits, including exactly at the budget', () => {
		const r = page([entity('a', filler(5, 'a'))]);
		const size = JSON.stringify(r).length;
		expect(fitSearchResult(r, 'q', undefined, NO_HITS, size)).toBe(r);
		expect(fitSearchResult(r, 'q', undefined, NO_HITS, size - 1)).not.toBe(r);
	});

	it('trims to the budget, keeps every entity and the paging fields, and counts what it left out', () => {
		const r = page([entity('hub', filler(300, 'h')), entity('small', filler(2, 's'))]);
		const before = JSON.stringify(r);
		const out = fitSearchResult(r, 'q', undefined, NO_HITS, 10_000);
		expect(JSON.stringify(out).length).toBeLessThanOrEqual(10_000);
		expect(out.entities.map(e => e.name)).toEqual(['hub', 'small']);
		expect(out.nextCursor).toBe('next');
		expect(out.totalCount).toBe(7);
		// The hub came first but did not use up the small entity's space.
		expect(out.entities[1].observations).toHaveLength(2);
		expect(out.entities[1]).not.toHaveProperty('observationsOmitted');
		expect(out.entities[0].observations.length).toBeGreaterThan(5);
		expect(out.entities[0].observations.length + out.entities[0].observationsOmitted!).toBe(300);
		expect(out.note).toContain(`${out.entities[0].observationsOmitted} observations left out`);
		expect(out).not.toHaveProperty('relationsOmitted');
		expect(JSON.stringify(r)).toBe(before); // input untouched
	});

	it('gives direct matches in one entity priority over filler in another', () => {
		const matches = Array.from({ length: 20 }, (_, i) => obs(`needle ${i} ${'y'.repeat(190)}`));
		const r = page([entity('other', filler(100, 'o')), entity('hub', [...filler(100, 'h'), ...matches])]);
		const out = fitSearchResult(r, 'needle', undefined, NO_HITS, 10_000);
		expect(out.entities[1].observations.filter(o => o.content.startsWith('needle'))).toHaveLength(20);
	});

	it('trims relations only past their share, and says so', () => {
		const relations = Array.from({ length: 200 }, (_, i) => ({
			from: 'a', to: `b${i}`, relationType: 'relates_to', createdAt: 'c', supersededAt: '',
		})) as PaginatedKnowledgeGraph['relations'];
		const out = fitSearchResult(page([entity('a', filler(100, 'a'))], relations), 'q', undefined, NO_HITS, 10_000);
		expect(JSON.stringify(out.relations).length).toBeLessThanOrEqual(2_502);
		expect(out.relations.length + out.relationsOmitted!).toBe(200);
		expect(out.note).toContain(`${out.relationsOmitted} relations`);
		expect(out.entities[0].observations.length).toBeGreaterThan(5);
	});
});
