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
 * entity, matches first; one-line hints for ten others; counts by memoryType for
 * the rest; and a size budget over the whole result. That decision gave the hints
 * to the ten newest. Since the review of 2026-12-24, matches that did not fit come
 * first, because in an entity with hundreds of rows the newest need not have
 * anything to do with the query.
 *
 * open_nodes keeps to the same budget in another way (shapeOpenedNodes): it is asked for
 * everything, so it shows the newest observations that fit and a cursor for the rest.
 *
 * Pure functions, no DB and no model (same rationale as rank-fusion.ts), so the
 * rules can be tested directly.
 */

import { createHash } from 'node:crypto';
import { observationHint } from './context-layers.js';
import type { Entity, KnowledgeGraph, Observation, PaginatedKnowledgeGraph, Relation } from './types.js';

/** Most observations of one entity returned with their full text. */
const FULL_PER_ENTITY = 3;

/** Most one-line hints per entity; see hintOrder for which rows get them. */
const HINTS_PER_ENTITY = 10;

/**
 * Largest search_nodes result, in characters of compact JSON. The tool sends that
 * same JSON as structuredContent and as text, so the limit holds for a client that
 * reads either one.
 *
 * Two clients set it. In the session transcripts from 2026-04 to 2026-12, Claude
 * Code showed search results up to about 45,000 characters and saved those from
 * about 50,000 to a file. Codex cut the middle out of memory results at about
 * 48,000 characters until October 2026, and in December it cut any tool output at
 * about 40,000. The room left below 40,000 is for the lines Codex adds and for text
 * that takes more than one byte per character.
 */
export const SEARCH_RESULT_CHAR_BUDGET = 36_000;

/**
 * Upper limit on the share of the budget kept free of full texts so that hints
 * still fit. One quarter, as in get_context_layers (12,000 full, 4,000 index).
 */
const HINT_SHARE = 0.25;

/**
 * Share of the budget relations may use. Without it, a page of 40 well-linked
 * entities can spend most of the budget on relations. The share is a judgement,
 * not a measured optimum: observations are what a search is for, and
 * get_connected_context lists relations.
 */
const RELATION_SHARE = 0.25;

/** An entity as search_nodes returns it. The added fields are present only when
 *  some of its observations are not shown in full. */
export type ShapedEntity = Entity & {
	/** All active observations the entity has. */
	observationCount?: number;
	/** One line per observation, in the order of hintOrder; see hintLine. */
	unshownHints?: string[];
	/** How many of the observations not shown in full matched the query, hinted ones included. */
	unshownMatches?: number;
	/** How many observations are neither shown nor hinted, by memoryType. */
	unshownCounts?: Record<string, number>;
};

/** A search result after shaping. relationsOmitted is present only when some were left out. */
export type ShapedSearchResult = Omit<PaginatedKnowledgeGraph, 'entities'> & {
	entities: ShapedEntity[];
	relationsOmitted?: number;
};

/**
 * Reduces text to its words: lower case, accents removed, everything that is not
 * a letter or digit turned into one space, with a space at each end so that
 * `includes` on two results compares whole words. This follows the tokenizer of
 * the full-text index (unicode61, remove_diacritics 2 in sqlite-store.ts), so a
 * row that index found is recognized here too.
 */
function wordsOf(text: string): string {
	return ` ${text.normalize('NFD').replace(/\p{M}+/gu, '').toLowerCase().replace(/[^\p{L}\p{N}]+/gu, ' ').trim()} `;
}

/** True when the query is the entity's name, however it is punctuated, or mentions the whole name. */
function isNamed(entityName: string, query: string): boolean {
	const name = wordsOf(entityName);
	const asked = wordsOf(query);
	if (name.trim() === '') return false;
	return asked.includes(name) || asked.replaceAll(' ', '') === name.replaceAll(' ', '');
}

/** An observation with the reasons it may be shown; see rankObservations. */
export type RankedRow = { o: Observation; matched: boolean; direct: boolean };

/** The order in which rows get a hint: direct ones in rank order, then the others newest first. */
function hintOrder(rows: readonly RankedRow[]): Observation[] {
	return [
		...rows.filter(r => r.direct).map(r => r.o),
		...rows.filter(r => !r.direct).map(r => r.o).sort(newestFirst),
	];
}

/**
 * Orders one entity's observations by how likely each is to be the reason the
 * entity was found, best first.
 *
 * Order of the keys: the requested memoryType, then text containing the whole
 * query, then text containing every word of it, then semantic-search hits
 * (closest first), then the number of query words present, then newest. Semantic
 * hits rank above word counts because for a query of several words they are
 * usually the only reason the entity matched, and common words would otherwise
 * push the matching row out. That risk is small when every word is required.
 *
 * Words that are in the entity's name are not required of its rows: they say
 * which entity is meant, and its rows seldom repeat them. When that is every word
 * of the query, the entity was found by its name: all its rows are direct, and only
 * type and age order them. Such a query asks how things stand now, and closeness to a
 * name says nothing about that. Ranked by closeness, a search for one thread of 266
 * rows put its 250th newest first and did not show the newest at all (2026-12-27).
 *
 * @param entityName - Name of the entity the observations belong to
 * @param observations - The entity's observations, as the store returned them
 * @param query - The caller's raw search text
 * @param memoryType - The caller's memoryType filter, if any
 * @param semanticHits - Observation content → closeness rank (0 = closest), filled by searchNodes
 * @returns A new array; the input is not modified. `matched` marks the rows found by the whole
 *   query, by all its words or by semantic search, within the requested type if there is one.
 *   `direct` marks those, every row of the requested type, and every row of an entity found by
 *   its name; direct rows sort before the rest.
 */
export function rankObservations(
	entityName: string,
	observations: readonly Observation[],
	query: string,
	memoryType: string | undefined,
	semanticHits: ReadonlyMap<string, number>,
): RankedRow[] {
	const phrase = query.trim().toLowerCase();
	// Words of one or two letters match almost any text, so they carry no signal.
	const words = [...new Set(phrase.split(/\s+/).filter(w => w.length > 2))];
	const inName = wordsOf(entityName);
	const asked = wordsOf(query).split(' ').filter(w => w !== '');
	const required = asked.filter(w => !inName.includes(` ${w} `));
	const spelledTogether = asked.join('') === inName.replaceAll(' ', '');
	const byName = asked.length > 0 && (required.length === 0 || spelledTogether);
	const keyed = observations.map(o => {
		const text = o.content.toLowerCase();
		const typed = memoryType !== undefined && o.memoryType === memoryType ? 1 : 0;
		const whole = !byName && phrase !== '' && text.includes(phrase) ? 1 : 0;
		// Empty for a name, so that no row counts as having every word of it.
		const plain = byName ? '' : wordsOf(o.content);
		const every = required.length > 0 && required.every(w => plain.includes(` ${w} `)) ? 1 : 0;
		const closeness = byName ? -Infinity : -(semanticHits.get(o.content) ?? Infinity);
		const hit = whole === 1 || every === 1 || closeness > -Infinity;
		return {
			o,
			matched: hit && (memoryType === undefined || typed === 1),
			direct: byName || typed === 1 || hit,
			keys: [typed, whole, every, closeness, byName ? 0 : words.filter(w => text.includes(w)).length],
		};
	});
	keyed.sort((a, b) => {
		for (let i = 0; i < a.keys.length; i++) {
			// Compared with !== first: subtracting two -Infinity keys would give NaN.
			if (a.keys[i] !== b.keys[i]) return b.keys[i] > a.keys[i] ? 1 : -1;
		}
		return newestFirst(a.o, b.o);
	});
	return keyed.map(({ o, matched, direct }) => ({ o, matched, direct }));
}

/** Characters an item adds to a JSON array: its own text plus the separating comma. */
function cost(item: unknown): number {
	return JSON.stringify(item).length + 1;
}

/**
 * One observation as a single line: date, type and short text. A summary is marked
 * because its words need not occur in the row, so a search for them may miss it.
 * An end date is shown so that a fact that has stopped being true does not read as
 * current.
 */
function hintLine(o: Observation): string {
	// Line breaks in the text would make the hint look like several.
	const text = observationHint(o.content, o.summary).replace(/\s+/g, ' ');
	const until = o.validUntil ? `(until ${o.validUntil.slice(0, 10)}) ` : '';
	const source = o.summary != null ? 'summary: ' : '';
	return `${o.createdAt.slice(0, 10)} [${o.memoryType ?? 'unclassified'}] ${until}${source}${text}`;
}

/** Counts observations by memoryType; untyped ones are counted as `unclassified`. */
function countByType(observations: readonly Observation[]): Record<string, number> {
	// No prototype: memoryType is free text, and on a plain object a type named
	// 'constructor' would find the inherited function instead of a missing count.
	const counts: Record<string, number> = Object.create(null);
	for (const o of observations) {
		const type = o.memoryType ?? 'unclassified';
		counts[type] = (counts[type] ?? 0) + 1;
	}
	return counts;
}

/**
 * Newest first. ISO 8601 UTC strings sort by time when compared as text. Rows
 * migrated without a date hold the word 'unknown', which would sort as newest, so
 * they are compared as an empty string and come last.
 */
function newestFirst(a: Observation, b: Observation): number {
	const [x, y] = [a, b].map(o => (o.createdAt === 'unknown' ? '' : o.createdAt));
	return y < x ? -1 : y > x ? 1 : 0;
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
 * The relations that fit their share of the budget. SUPERSEDES first: without it, an
 * entity that has been replaced reads as current.
 */
function keepRelations(all: readonly Relation[], budget: number): Relation[] {
	const isReplacement = (r: Relation) => r.relationType.toUpperCase() === 'SUPERSEDES';
	const byWeight = [...all.filter(isReplacement), ...all.filter(r => !isReplacement(r))];
	const kept = [0];
	takeInRounds([byWeight], kept, budget * RELATION_SHARE);
	return byWeight.slice(0, kept[0]);
}

/**
 * Turns a store result into what search_nodes returns. Per entity: up to three
 * observations in full and one-line hints for ten others, both in the order of
 * rankObservations; counts by memoryType for the rest. An entity with three or fewer observations
 * keeps them all and gains no fields, as long as the budget allows.
 *
 * What the budget cuts is not lost silently: a full text that does not fit can
 * become a hint, and a hint that does not fit is counted.
 *
 * Entities themselves are always kept, because dropping one here would break
 * cursor paging, which resumes after the last entity of the page. A page of very
 * many with long names can therefore end over the budget; the search_nodes handler
 * then asks the store for a shorter page.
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
	const relations = keepRelations(result.relations, budget);
	const relationsOmitted = result.relations.length - relations.length;
	const outer = { ...result, relations, ...(relationsOmitted > 0 ? { relationsOmitted } : {}) };

	// The space everything else shares: the budget minus the entities with no text,
	// each priced as if all its observations ended up in the counts.
	const shells = result.entities.map(e => ({
		...e, observations: [], observationCount: e.observations.length, unshownHints: [], unshownMatches: e.observations.length, unshownCounts: countByType(e.observations),
	}));
	const space = budget - JSON.stringify({ ...outer, entities: shells }).length;

	const ranked = result.entities.map(e => rankObservations(e.name, e.observations, query, memoryType, semanticHits));

	// Hold back room for hints, but no more than they could use.
	const hintsWanted = ranked
		.filter(rows => rows.length > FULL_PER_ENTITY)
		.flatMap(rows => hintOrder(rows).slice(0, HINTS_PER_ENTITY))
		.reduce((sum, o) => sum + cost(hintLine(o)), 0);
	const heldBack = Math.min(hintsWanted, budget * HINT_SHARE);

	// Full texts: one for each entity the query names, since its own rows seldom repeat
	// its name and so match nothing; then direct matches of every entity; then
	// whatever else fits.
	// summary is only for hints; the tool's schema has no such field on observations.
	const full = ranked.map(rows => rows.slice(0, FULL_PER_ENTITY).map(({ o: { summary: _unused, ...shown } }) => shown));
	const shown = result.entities.map(() => 0);
	const named = full.map((rows, i) => (isNamed(result.entities[i].name, query) ? rows.slice(0, 1) : []));
	const afterNamed = takeInRounds(named, shown, space - heldBack);
	const afterMatches = takeInRounds(full.map((rows, i) => rows.filter((_, k) => ranked[i][k].direct)), shown, afterNamed);
	const afterFull = takeInRounds(full, shown, afterMatches);

	const unshown = ranked.map((rows, i) => hintOrder(rows.slice(shown[i])));
	const hints = unshown.map(rows => rows.slice(0, HINTS_PER_ENTITY).map(hintLine));
	const hinted = result.entities.map(() => 0);
	takeInRounds(hints, hinted, afterFull + heldBack);

	const entities = result.entities.map((e, i): ShapedEntity => {
		const rest = unshown[i].slice(hinted[i]);
		const unshownMatches = ranked[i].slice(shown[i]).filter(row => row.matched).length;
		return {
			...e,
			observations: full[i].slice(0, shown[i]),
			...(unshown[i].length > 0 ? { observationCount: e.observations.length } : {}),
			...(hinted[i] > 0 ? { unshownHints: hints[i].slice(0, hinted[i]) } : {}),
			...(unshownMatches > 0 ? { unshownMatches } : {}),
			...(rest.length > 0 ? { unshownCounts: countByType(rest) } : {}),
		};
	});
	return { ...outer, entities };
}

/** An entity as open_nodes returns it. The added fields are present only when the answer
 *  does not show all of its observations. */
export type OpenedEntity = Entity & {
	/** All active observations the entity has. */
	observationCount?: number;
	/** Where the next answer continues; absent when no older observation is left. */
	nextCursor?: string;
};

/** What open_nodes returns. relationsOmitted is present only when some were left out. */
export type OpenedNodes = { entities: OpenedEntity[]; relations: Relation[]; relationsOmitted?: number };

/** A short hash of a text, in hexadecimal. */
function shortHash(text: string, length: number): string {
	return createHash('sha256').update(text).digest('hex').slice(0, length);
}

/**
 * The place of a row in open_nodes' order: its date, and a hash of its text because rows
 * written together share a date. Within one entity no two active rows have the same text.
 * A row number would not do: the weekly cleanup replaces rows while it reads, which moves
 * every later row and would make it skip some.
 */
function rowKey(o: Observation): string {
	return `${o.createdAt}/${shortHash(o.content, 12)}`;
}

/** Newest first by row key; rows without a date come last. Equal dates go by hash, ascending. */
function byRowKey(a: string, b: string): number {
	const [dateA, dateB] = [a, b].map(k => k.slice(0, -13).replace(/^unknown$/, ''));
	if (dateA !== dateB) return dateA < dateB ? 1 : -1;
	const [hashA, hashB] = [a, b].map(k => k.slice(-12));
	return hashA < hashB ? -1 : hashA > hashB ? 1 : 0;
}

/** The key before every row: '~' sorts after any date. For an entity of which nothing fit. */
const BEFORE_ALL_ROWS = '~/000000000000';

/**
 * The end of a cursor, after the row key: a mark of its entity and asOf. With another of
 * either, rows would be skipped without a sign, so shapeOpenedNodes refuses it.
 */
function openMark(entityName: string, asOf: string | undefined): string {
	return shortHash(`${entityName}\n${asOf ?? ''}`, 6);
}

/**
 * Turns opened entities into an answer that fits the budget: for each, its newest
 * observations in full, as many as fit, and a cursor when older ones are left. Entities
 * share the space in rounds, so a large one does not push out the others.
 *
 * Unlike a search it does not choose by relevance and gives no hints, because the caller
 * asked for the entity itself and can read all of it, page by page.
 *
 * @param graph - What store.openNodes returned; not modified
 * @param cursor - nextCursor of an earlier answer; the caller then opens that one entity
 * @param budget - Character limit; a parameter so tests can use small values
 * @param asOf - The date the caller asked about, if any; only to check the cursor
 * @throws When the cursor belongs to another entity or asOf, or when there are too many
 *   entities for one answer
 */
export function shapeOpenedNodes(
	graph: Readonly<KnowledgeGraph>,
	cursor?: string,
	budget: number = SEARCH_RESULT_CHAR_BUDGET,
	asOf?: string,
): OpenedNodes {
	const whole = cursor === undefined || /\/[0-9a-f]{12}\.[0-9a-f]{6}$/.test(cursor);
	if (!whole || (cursor !== undefined && graph.entities.some(e => openMark(e.name, asOf) !== cursor.slice(-6)))) {
		throw new Error('This cursor is damaged, or belongs to another entity or another asOf. Use the nextCursor that came with this entity, and the same asOf.');
	}
	const after = cursor?.slice(0, -7);

	// The first answer has shown the relations, so later ones leave the space to text.
	const relations = cursor === undefined ? keepRelations(graph.relations, budget) : [];
	const relationsOmitted = graph.relations.length - relations.length;
	const outer = { relations, ...(relationsOmitted > 0 ? { relationsOmitted } : {}) };

	const rows = graph.entities.map(e => e.observations
		.map(o => ({ o, key: rowKey(o) }))
		.filter(row => after === undefined || byRowKey(row.key, after) > 0)
		.sort((a, b) => byRowKey(a.key, b.key)));
	const texts = rows.map(r => r.map(row => row.o));

	const shells = graph.entities.map((e, i) => ({
		...e, observations: [],
		...(rows[i].length > 0 ? { observationCount: e.observations.length, nextCursor: `${rows[i][0].key}.${openMark(e.name, asOf)}` } : {}),
	}));
	const space = budget - JSON.stringify({ entities: shells, ...outer }).length;
	if (space < 0 && shells.length > 1) {
		throw new Error(`${shells.length} entities are too many for one answer: their names and relations alone fill it. Open fewer at a time.`);
	}
	const shown = texts.map(() => 0);
	takeInRounds(texts, shown, space);
	// One entity always gets a row, or a row larger than the budget would end the paging.
	if (texts.length === 1 && shown[0] === 0 && texts[0].length > 0) shown[0] = 1;

	const entities = graph.entities.map((e, i): OpenedEntity => ({
		...e,
		observations: texts[i].slice(0, shown[i]),
		...(shown[i] < e.observations.length ? { observationCount: e.observations.length } : {}),
		...(shown[i] < texts[i].length ? { nextCursor: `${rows[i][shown[i] - 1]?.key ?? BEFORE_ALL_ROWS}.${openMark(e.name, asOf)}` } : {}),
	}));
	return { entities, ...outer };
}
