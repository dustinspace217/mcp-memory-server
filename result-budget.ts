/**
 * result-budget.ts — decides how much of each entity a search_nodes result shows.
 *
 * Why it exists: `limit` bounds the number of ENTITIES, but each entity came
 * back with every active observation it has. A few hub entities hold hundreds of
 * them, and almost every search matches a hub, so responses ran to megabytes.
 * Claude Code refuses a result that size or saves it to a file, so the session
 * that asked sees none of it in the reply.
 *
 * The design was decided on 2026-12-02: at most three observations in full per
 * entity, matches first; one-line hints for the ten newest others; counts by
 * memoryType for the rest; and a size budget over the whole result.
 *
 * Pure functions, no DB and no model (same rationale as rank-fusion.ts), so the
 * rules can be tested directly.
 */

import { observationHint } from './context-layers.js';
import type { Entity, Observation, PaginatedKnowledgeGraph } from './types.js';

/** Most observations of one entity returned with their full text. */
const FULL_PER_ENTITY = 3;

/** Most one-line hints per entity, taken from the newest observations not shown in full. */
const HINTS_PER_ENTITY = 10;

/**
 * Largest search_nodes result, in characters of compact JSON. Compact JSON is
 * measured because Claude Code reads structuredContent, not the indented text
 * copy. In the session transcripts from 2026-04 to 2026-12, the largest search
 * result shown to a session inline was about 45,000 characters and the smallest
 * one saved to a file was about 50,000.
 */
export const SEARCH_RESULT_CHAR_BUDGET = 48_000;

/**
 * Upper limit on the share of the budget kept free of full texts so that hints
 * still fit. One quarter, as in get_context_layers (12,000 full, 4,000 index).
 */
const HINT_SHARE = 0.25;

/**
 * Share of the budget relations may use. Without it, a page of 40 well-linked
 * entities can spend most of the budget on relations. The share is a judgement,
 * not a measured optimum: observations are what a search is for, and open_nodes
 * returns every relation.
 */
const RELATION_SHARE = 0.25;

/** An entity as search_nodes returns it. The added fields are present only when
 *  some of its observations are not shown in full. */
export type ShapedEntity = Entity & {
	/** All active observations the entity has. */
	observationCount?: number;
	/** `date [memoryType] hint`, newest first. */
	unshownHints?: string[];
	/** How many observations are neither shown nor hinted, by memoryType. */
	unshownCounts?: Record<string, number>;
};

/** A search result after shaping. relationsOmitted is present only when some were left out. */
export type ShapedSearchResult = Omit<PaginatedKnowledgeGraph, 'entities'> & {
	entities: ShapedEntity[];
	relationsOmitted?: number;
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
		return newestFirst(a.o, b.o);
	});
	return keyed.map(({ o, direct }) => ({ o, direct }));
}

/** Characters an item adds to a JSON array: its own text plus the separating comma. */
function cost(item: unknown): number {
	return JSON.stringify(item).length + 1;
}

/** One observation as a single line: date, type and short text. */
function hintLine(o: Observation): string {
	// Line breaks in the text would make the hint look like several.
	const text = observationHint(o.content, o.summary).replace(/\s+/g, ' ');
	return `${o.createdAt.slice(0, 10)} [${o.memoryType ?? 'unclassified'}] ${text}`;
}

/** Counts observations by memoryType; untyped ones are counted as `unclassified`. */
function countByType(observations: readonly Observation[]): Record<string, number> {
	const counts: Record<string, number> = {};
	for (const o of observations) {
		const type = o.memoryType ?? 'unclassified';
		counts[type] = (counts[type] ?? 0) + 1;
	}
	return counts;
}

/** Newest first. ISO 8601 UTC strings sort by time when compared as text. */
function newestFirst(a: Observation, b: Observation): number {
	return b.createdAt < a.createdAt ? -1 : b.createdAt > a.createdAt ? 1 : 0;
}

/**
 * Hands out space in rounds, one item per queue in order, so the first entities
 * cannot use it all. A queue stops at its first item that does not fit.
 *
 * @param queues - One list per entity, best item first
 * @param taken - How many items of each queue are already taken; updated in place
 * @param space - Characters available
 * @returns Characters left over
 */
function takeInRounds(queues: readonly (readonly unknown[])[], taken: number[], space: number): number {
	let open = queues.map((_, i) => i);
	// Each round takes an item from a queue or drops the queue, so there is at most
	// one round more than the longest queue has items.
	while (open.length > 0) {
		open = open.filter(i => {
			if (taken[i] >= queues[i].length) return false;
			const c = cost(queues[i][taken[i]]);
			if (c > space) return false;
			space -= c;
			taken[i]++;
			return true;
		});
	}
	return space;
}

/**
 * Turns a store result into what search_nodes returns. Per entity: up to three
 * observations in full, matches first; one-line hints for the ten newest others;
 * counts by memoryType for the rest. An entity with three or fewer observations
 * keeps them all and gains no fields, as long as the budget allows.
 *
 * What the budget cuts is not lost silently: a full text that does not fit can
 * become a hint, and a hint that does not fit is counted.
 *
 * Entities themselves are always kept, so a page of very many can end over the
 * budget; dropping one would break cursor paging, which resumes after the last
 * entity of the page.
 *
 * @param result - What store.searchNodes returned; not modified
 * @param query - The caller's raw search text
 * @param memoryType - The caller's memoryType filter, if any
 * @param semanticHits - See rankObservations
 * @param budget - Character limit; a parameter so tests can use small values
 */
export function shapeSearchResult(
	result: Readonly<PaginatedKnowledgeGraph>,
	query: string,
	memoryType: string | undefined,
	semanticHits: ReadonlyMap<string, number>,
	budget: number = SEARCH_RESULT_CHAR_BUDGET,
): ShapedSearchResult {
	const relationsKept = [0];
	takeInRounds([result.relations], relationsKept, budget * RELATION_SHARE);
	const relations = result.relations.slice(0, relationsKept[0]);
	const relationsOmitted = result.relations.length - relations.length;
	const outer = { ...result, relations, ...(relationsOmitted > 0 ? { relationsOmitted } : {}) };

	// The space everything else shares: the budget minus the entities with no text,
	// each priced as if all its observations ended up in the counts.
	const shells = result.entities.map(e => ({
		...e, observations: [], observationCount: e.observations.length, unshownHints: [], unshownCounts: countByType(e.observations),
	}));
	const space = budget - JSON.stringify({ ...outer, entities: shells }).length;

	// Hold back room for hints, but no more than they could use.
	const hintsWanted = result.entities
		.filter(e => e.observations.length > FULL_PER_ENTITY)
		.flatMap(e => [...e.observations].sort(newestFirst).slice(0, HINTS_PER_ENTITY))
		.reduce((sum, o) => sum + cost(hintLine(o)), 0);
	const heldBack = Math.min(hintsWanted, budget * HINT_SHARE);

	// Full texts: direct matches of every entity first, then whatever else fits.
	const ranked = result.entities.map(e =>
		rankObservations(e.observations, query, memoryType, semanticHits).slice(0, FULL_PER_ENTITY));
	// summary is only for hints; the tool's schema has no such field on observations.
	const full = ranked.map(rows => rows.map(({ o: { summary: _unused, ...shown } }) => shown));
	const shown = result.entities.map(() => 0);
	const afterMatches = takeInRounds(full.map((rows, i) => rows.filter((_, k) => ranked[i][k].direct)), shown, space - heldBack);
	const afterFull = takeInRounds(full, shown, afterMatches);

	const unshown = result.entities.map((e, i) => {
		const inFull = new Set(ranked[i].slice(0, shown[i]).map(r => r.o));
		return e.observations.filter(o => !inFull.has(o)).sort(newestFirst);
	});
	const hints = unshown.map(rows => rows.slice(0, HINTS_PER_ENTITY).map(hintLine));
	const hinted = result.entities.map(() => 0);
	takeInRounds(hints, hinted, afterFull + heldBack);

	const entities = result.entities.map((e, i): ShapedEntity => {
		const rest = unshown[i].slice(hinted[i]);
		return {
			...e,
			observations: full[i].slice(0, shown[i]),
			...(unshown[i].length > 0 ? { observationCount: e.observations.length } : {}),
			...(hinted[i] > 0 ? { unshownHints: hints[i].slice(0, hinted[i]) } : {}),
			...(rest.length > 0 ? { unshownCounts: countByType(rest) } : {}),
		};
	});
	return { ...outer, entities };
}
