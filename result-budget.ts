/**
 * result-budget.ts — keeps a search_nodes response small enough to be read.
 *
 * Why it exists: `limit` bounds the number of ENTITIES, but each entity came
 * back with every active observation it has. A few hub entities hold hundreds of
 * them, and almost every search matches a hub, so responses ran to megabytes.
 * Claude Code refuses a result that size or saves it to a file, so the session
 * that asked sees none of it in the reply.
 *
 * Pure functions, no DB and no model (same rationale as rank-fusion.ts), so the
 * trimming rules can be tested directly.
 */

import type { Entity, Observation, PaginatedKnowledgeGraph } from './types.js';

/**
 * Largest search_nodes result, in characters of compact JSON, returned whole.
 * Compact JSON is measured because Claude Code reads structuredContent, not the
 * indented text copy. In the session transcripts from 2026-04 to 2026-12, the
 * largest search result shown to a session inline was about 45,000 characters
 * and the smallest one spilled to a file was about 50,000. A result under this
 * value is therefore returned exactly as before.
 */
export const SEARCH_RESULT_CHAR_BUDGET = 48_000;

/**
 * Share of the budget relations may use when a result has to be trimmed.
 * Without it, a page of 40 well-linked entities can spend most of the budget on
 * relations. The share is a judgement, not a measured optimum:
 * observations are what a search is for, and open_nodes returns every relation.
 */
const RELATION_SHARE = 0.25;

/** Characters set aside for the note and the omission counts added by trimming. */
const NOTE_RESERVE = 600;

/** An entity in a trimmed result; the count is absent when nothing was left out. */
export type TrimmedEntity = Entity & { observationsOmitted?: number };

/** A search result after fitting. The optional fields appear only when something was left out. */
export type FittedSearchResult = Omit<PaginatedKnowledgeGraph, 'entities'> & {
	entities: TrimmedEntity[];
	relationsOmitted?: number;
	note?: string;
};

/**
 * Orders one entity's observations by how likely each is to be the reason the
 * entity was found, best first.
 *
 * Order of the keys: the requested memoryType, then text containing the whole
 * query, then semantic-search hits (closest first), then the number of query
 * words present, then newest. Semantic hits rank above word counts because for a
 * query of several words they are usually the only reason the entity matched, and
 * common words would otherwise push the matching row out.
 *
 * @param observations - The entity's observations, as the store returned them
 * @param query - The caller's raw search text
 * @param memoryType - The caller's memoryType filter, if any
 * @param semanticHits - Observation content → closeness rank (0 = closest), filled by searchNodes
 * @returns A new array; `direct` marks the rows found by type, whole query or semantic search,
 *   which all sort before the rest. The input is not modified.
 */
export function rankObservations(
	observations: readonly Observation[],
	query: string,
	memoryType: string | undefined,
	semanticHits: ReadonlyMap<string, number>,
): { o: Observation; direct: boolean }[] {
	const phrase = query.trim().toLowerCase();
	// Words of one or two letters match almost any text, so they carry no signal.
	const words = [...new Set(phrase.split(/\s+/).filter(w => w.length > 2))];
	const keyed = observations.map(o => {
		const text = o.content.toLowerCase();
		const typed = memoryType !== undefined && o.memoryType === memoryType ? 1 : 0;
		const whole = phrase !== '' && text.includes(phrase) ? 1 : 0;
		const closeness = -(semanticHits.get(o.content) ?? Infinity);
		return {
			o,
			direct: typed === 1 || whole === 1 || closeness > -Infinity,
			keys: [typed, whole, closeness, words.filter(w => text.includes(w)).length],
		};
	});
	keyed.sort((a, b) => {
		for (let i = 0; i < a.keys.length; i++) {
			// Compared with !== first: subtracting two -Infinity keys would give NaN.
			if (a.keys[i] !== b.keys[i]) return b.keys[i] > a.keys[i] ? 1 : -1;
		}
		return b.o.createdAt < a.o.createdAt ? -1 : b.o.createdAt > a.o.createdAt ? 1 : 0;
	});
	return keyed.map(({ o, direct }) => ({ o, direct }));
}

/**
 * Returns the result unchanged when it fits the budget; otherwise keeps every
 * entity but only its best observations, and says how many were left out.
 *
 * Observations are handed out in rounds, one per entity in result order, so one
 * hub cannot use up the space of the entities after it. Direct matches go first
 * across all entities; the rest only fill what space remains. In each of those
 * two passes an entity stops at the first observation that does not fit.
 *
 * The entity shells (name, type, timestamps) are always kept, so a page of very
 * many entities can end slightly over the budget; dropping entities would break
 * cursor paging, which resumes after the last entity of the page.
 *
 * @param result - What store.searchNodes returned; not modified
 * @param query - The caller's raw search text
 * @param memoryType - The caller's memoryType filter, if any
 * @param semanticHits - See rankObservations
 * @param budget - Character limit; a parameter so tests can use small values
 */
export function fitSearchResult(
	result: Readonly<PaginatedKnowledgeGraph>,
	query: string,
	memoryType: string | undefined,
	semanticHits: ReadonlyMap<string, number>,
	budget: number = SEARCH_RESULT_CHAR_BUDGET,
): FittedSearchResult {
	if (JSON.stringify(result).length <= budget) return result;

	const relations: PaginatedKnowledgeGraph['relations'] = [];
	let relationChars = 0;
	for (const r of result.relations) {
		const cost = JSON.stringify(r).length + 1; // +1 for the separating comma
		if (relationChars + cost > budget * RELATION_SHARE) break;
		relations.push(r);
		relationChars += cost;
	}

	const queues = result.entities.map(e => rankObservations(e.observations, query, memoryType, semanticHits));
	const kept: Observation[][] = result.entities.map(() => []);
	const shells = result.entities.map(e => ({ ...e, observations: [], observationsOmitted: e.observations.length }));
	let used = JSON.stringify({ ...result, entities: shells, relations }).length + NOTE_RESERVE;

	for (const directOnly of [true, false]) {
		// Entities still taking observations. Each round either advances an entity's
		// queue or removes the entity, so the loop ends after at most one round per
		// observation of the longest queue.
		let open = queues.map((_, i) => i);
		while (open.length > 0) {
			open = open.filter(i => {
				const next = queues[i][kept[i].length];
				if (next === undefined || (directOnly && !next.direct)) return false;
				const cost = JSON.stringify(next.o).length + 1;
				if (used + cost > budget) return false;
				kept[i].push(next.o);
				used += cost;
				return true;
			});
		}
	}

	const entities: TrimmedEntity[] = result.entities.map((e, i) => {
		const omitted = e.observations.length - kept[i].length;
		return { ...e, observations: kept[i], ...(omitted > 0 ? { observationsOmitted: omitted } : {}) };
	});
	const omittedTotal = entities.reduce((sum, e) => sum + (e.observationsOmitted ?? 0), 0);
	const relationsOmitted = result.relations.length - relations.length;
	return {
		...result,
		entities,
		relations,
		...(relationsOmitted > 0 ? { relationsOmitted } : {}),
		note: `Trimmed to fit: ${omittedTotal} observations left out (observationsOmitted on each entity)` +
			`${relationsOmitted > 0 ? ` and ${relationsOmitted} relations` : ''}. ` +
			'The observations closest to the query were kept first. A missing observation is not proof that none exists: ' +
			'search again with more specific text, or call open_nodes for everything on an entity (which can be very large).',
	};
}
