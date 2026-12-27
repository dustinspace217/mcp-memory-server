/**
 * In-process McpServer harness tests (Issue #81)
 *
 * WHY THIS FILE EXISTS: every other MCP-tool test (mcp-tools.test.ts) validates
 * hand-copied MIRROR schemas, not the production Zod chains, and NEVER
 * instantiates an McpServer. That leaves two things with zero CI coverage:
 *   1. the REAL tool handlers registered in index.ts (they close over the
 *      module-level `store`), and
 *   2. the outputSchema DECLARATIONS the server advertises via tools/list —
 *      the contract clients discover fields through.
 * The class this guards against has bitten repeatedly (#58, #86, #87): an
 * output key the store produces but the schema never declares, invisible to
 * all 700+ store-level tests.
 *
 * WHAT THE SDK'S OUTPUT VALIDATION ACTUALLY DOES (verified empirically
 * 2026-07-04 against the installed SDK, correcting this file's original
 * premise): validateToolOutput THROWS when structuredContent fails the
 * declared schema (e.g. a declared-required field is missing), but it does
 * NOT strip undeclared keys — the original result object is forwarded to the
 * client unmodified (mcp.js validates then `return result`; the parse's
 * stripped copy is discarded). So "delete a declaration and the key vanishes
 * from responses" is FALSE; what deleting a declaration DOES change is the
 * tools/list-advertised outputSchema JSON. The schema-drift guard in case (a)
 * therefore asserts against tools/list, and the end-to-end structuredContent
 * assertions pin the handler WIRING (store → handler → client), not stripping
 * behavior.
 *
 * HOW: index.ts exports a TEST-ONLY seam, wireForTesting(store), that points
 * the module-level `store` at a test instance and returns the already-registered
 * McpServer. We drive that server through a linked in-memory transport with a
 * real MCP Client, so requests traverse the exact production path — Zod input
 * validation, handler, Zod output validation — end to end.
 *
 * CONNECT-ONCE PATTERN (documented SDK constraint): the module-level server can
 * only connect once per process. So beforeAll connects it once; each test swaps
 * the underlying store via wireForTesting (handlers read `store` per-call, so the
 * swap takes effect without reconnecting). This is the pattern the Issue #81
 * design anticipated.
 *
 * Pool 1 (vectors off): inherits MEMORY_VECTOR_SEARCH=off / SKIP_VECTOR_INTEGRATION
 * from the suite env. None of these cases needs the embedding model.
 */

import { describe, it, expect, beforeAll, afterAll, beforeEach, afterEach } from 'vitest';
import { promises as fs } from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import type { GraphStore } from '../types.js';
import { SEARCH_RESULT_CHAR_BUDGET, type ShapedSearchResult } from '../result-budget.js';

const testDir = path.dirname(fileURLToPath(import.meta.url));

// Sidecar suffixes SQLite leaves next to the .db (WAL/SHM); '.tmp' is a harmless
// defensive leftover — the same cleanup set knowledge-graph.test.ts uses.
const SIDECARS = ['', '.tmp', '-wal', '-shm'];
async function unlinkAll(basePath: string): Promise<void> {
	for (const suffix of SIDECARS) {
		try { await fs.unlink(basePath + suffix); } catch { /* ignore missing */ }
	}
}

describe('in-process McpServer harness (Issue #81)', () => {
	// The dynamically-imported index module — imported inside beforeAll so we can
	// set MEMORY_SKIP_MAIN before the module's top-level code runs (that guard is
	// what stops the import from booting stdio + opening the default DB).
	let mod: typeof import('../index.js');
	let client: Client;
	// The store the server was CONNECTED with. Only exists to give beforeAll a
	// store to obtain the server from; per-test stores replace it via
	// wireForTesting. Closed in afterAll.
	let bootStore: GraphStore;
	let bootPath: string;
	// The active per-test store and its temp path.
	let store: GraphStore;
	let storePath: string;

	beforeAll(async () => {
		// MUST be set before importing index.ts — its module scope invokes main()
		// unless this is '1' (the guard added for Issue #81).
		process.env.MEMORY_SKIP_MAIN = '1';
		mod = await import('../index.js');

		// Boot a store solely to acquire and connect the server once. Handlers read
		// the module-level `store` per-call, so the connection is store-agnostic —
		// later per-test wireForTesting swaps are picked up without reconnecting.
		bootPath = path.join(testDir, `harness-boot-${Date.now()}.db`);
		bootStore = new mod.SqliteStore(bootPath);
		await bootStore.init();
		const server = mod.wireForTesting(bootStore);

		const [clientTx, serverTx] = InMemoryTransport.createLinkedPair();
		await server.connect(serverTx);
		client = new Client({ name: 'harness', version: '0' });
		await client.connect(clientTx);
	});

	afterAll(async () => {
		await client.close();
		await bootStore.close();
		await unlinkAll(bootPath);
		// Restore the env so no later code in this worker inherits the guard.
		// (Vitest's default forks pool isolates per file, so this is belt-and-
		// suspenders — but env mutations should be symmetric on principle.)
		delete process.env.MEMORY_SKIP_MAIN;
	});

	beforeEach(async () => {
		// Fresh SqliteStore per test (unique path via Date.now(), same convention as
		// the existing SQLite test section). wireForTesting repoints the connected
		// server's handlers at it.
		storePath = path.join(testDir, `harness-${Date.now()}.db`);
		store = new mod.SqliteStore(storePath);
		await store.init();
		mod.wireForTesting(store);
	});

	afterEach(async () => {
		await store.close();
		await unlinkAll(storePath);
	});

	// callTool for cases we expect to FAIL input validation. On the installed SDK
	// version, an inputSchema violation comes back as a RESULT with isError:true
	// (a text-content error message) — NOT a rejected promise. We still catch, so
	// a future SDK that rejects instead would keep passing; the helper normalizes
	// both paths to one boolean and the tests don't depend on which one fires.
	async function callExpectingError(
		name: string,
		args: Record<string, unknown>,
	): Promise<{ isError: boolean; threw: boolean }> {
		try {
			const res = await client.callTool({ name, arguments: args });
			return { isError: res.isError === true, threw: false };
		} catch {
			return { isError: true, threw: true };
		}
	}

	// ------------------------------------------------------------------
	// (a) L1Index: declared in the advertised schema AND wired end-to-end
	// ------------------------------------------------------------------
	// Two independent pins. (1) DECLARATION GUARD: the v16 L1Index key must appear
	// in get_context_layers' tools/list-advertised outputSchema — deleting the
	// declaration changes that JSON, so this assertion fails on schema drift (the
	// SDK does NOT strip undeclared keys from responses, so a response-side check
	// alone cannot catch drift — see the header comment). (2) WIRING: seed enough
	// featured L1 content to overflow the 12000-char featured budget, plus a
	// low-importance overflow entity, and assert L1Index comes back through the
	// CLIENT with its four fields.
	it('(a) declares L1Index in the advertised schema and surfaces it on featured-budget overflow', async () => {
		// (1) Declaration guard against tools/list.
		const tools = await client.listTools();
		const gcl = tools.tools.find((t) => t.name === 'get_context_layers');
		expect(gcl).toBeDefined();
		const gclProps = (gcl!.outputSchema as { properties?: Record<string, unknown> })?.properties ?? {};
		expect('L1Index' in gclProps).toBe(true);
		// 13 unique ~1000-char L1 observations at importance 5 on one entity.
		// charCost = entityName.length + content.length ≈ 1015 each; 13 × ≈1015
		// exceeds the 12000-char featured budget, forcing overflow into the index.
		const fillerName = 'featured-filler';
		const fillerContents = Array.from({ length: 13 }, (_, i) =>
			`filler-${i}-${'x'.repeat(990)}`);
		await store.createEntities([
			{ name: fillerName, entityType: 'note', observations: fillerContents },
		]);
		await store.setObservationMetadata(
			fillerContents.map((content) => ({
				entityName: fillerName, content, importance: 5, contextLayer: 'L1' as const,
			})),
		);

		// A separate low-importance L1 entity whose single observation is guaranteed
		// to be unfeatured (importance 1 sorts last) → it lands in L1Index.
		const overflowName = 'overflow-entity';
		const overflowContent = 'this overflow observation is definitely longer than one hundred characters so the auto-hint gets truncated with an ellipsis';
		await store.createEntities([
			{ name: overflowName, entityType: 'topic', observations: [overflowContent] },
		]);
		await store.setObservationMetadata([
			{ entityName: overflowName, content: overflowContent, importance: 1, contextLayer: 'L1' },
		]);

		const res = await client.callTool({ name: 'get_context_layers', arguments: {} });
		const sc = res.structuredContent as {
			L1Index?: Array<{ entityName: string; entityType: string; observationCount: number; hint: string }>;
		};

		expect(sc.L1Index).toBeDefined();
		const overflowEntry = sc.L1Index!.find((e) => e.entityName === overflowName);
		expect(overflowEntry).toBeDefined();
		expect(overflowEntry!.entityType).toBe('topic');
		expect(overflowEntry!.observationCount).toBe(1);
		expect(typeof overflowEntry!.hint).toBe('string');
		expect(overflowEntry!.hint.length).toBeGreaterThan(0);
	});

	// ------------------------------------------------------------------
	// (b) summary Zod binds on the production schema
	// ------------------------------------------------------------------
	// set_observation_metadata's summary field is .min(1).max(200).nullable(). This
	// exercises the real chain through the SDK: 201 chars rejected, '' rejected, a
	// valid summary accepted AND reflected as the L1Index hint on the next read.
	it('(b) enforces summary bounds and reflects a valid summary in the L1Index hint', async () => {
		// One overflow L1 entity (importance 1) that will appear in L1Index — plus
		// featured filler so the featured budget overflows and the index is built.
		const fillerName = 'summary-filler';
		const fillerContents = Array.from({ length: 13 }, (_, i) =>
			`sfiller-${i}-${'x'.repeat(990)}`);
		await store.createEntities([
			{ name: fillerName, entityType: 'note', observations: fillerContents },
		]);
		await store.setObservationMetadata(
			fillerContents.map((content) => ({
				entityName: fillerName, content, importance: 5, contextLayer: 'L1' as const,
			})),
		);

		const targetName = 'summary-target';
		const targetContent = 'original content that is comfortably longer than one hundred characters so its auto-hint differs from the explicit summary we will set';
		await store.createEntities([
			{ name: targetName, entityType: 'topic', observations: [targetContent] },
		]);
		await store.setObservationMetadata([
			{ entityName: targetName, content: targetContent, importance: 1, contextLayer: 'L1' },
		]);

		// 201 chars → over the .max(200) bound → rejected.
		const tooLong = await callExpectingError('set_observation_metadata', {
			updates: [{ entityName: targetName, content: targetContent, summary: 'y'.repeat(201) }],
		});
		expect(tooLong.isError).toBe(true);

		// '' → under the .min(1) bound → rejected.
		const empty = await callExpectingError('set_observation_metadata', {
			updates: [{ entityName: targetName, content: targetContent, summary: '' }],
		});
		expect(empty.isError).toBe(true);

		// A valid ≤200 summary → success (updated:1).
		const validSummary = 'concise hand-written summary override';
		const ok = await client.callTool({
			name: 'set_observation_metadata',
			arguments: { updates: [{ entityName: targetName, content: targetContent, summary: validSummary }] },
		});
		expect((ok.structuredContent as { updated: number }).updated).toBe(1);

		// The next get_context_layers must show the summary as this entity's hint
		// (buildL1Index uses `summary ?? first-100-chars`, and this entity has one obs).
		const res = await client.callTool({ name: 'get_context_layers', arguments: {} });
		const sc = res.structuredContent as {
			L1Index?: Array<{ entityName: string; hint: string }>;
		};
		const entry = sc.L1Index!.find((e) => e.entityName === targetName);
		expect(entry).toBeDefined();
		expect(entry!.hint).toBe(validSummary);
	});

	// (Case (c) — rankingUnavailable surfaced from a JSONL store — was removed in
	// the v1.6.0 JSONL retirement: the backend and the flag both no longer exist.
	// Case (a) still covers the tools/list declaration-guard pattern.)

	// ------------------------------------------------------------------
	// (d) read_graph relation contract fields survive; unset validFrom is absent
	// ------------------------------------------------------------------
	// RelationOutputSchema declares from/to/relationType/createdAt (always present)
	// and validFrom/validUntil (present only when the caller set them). This pins
	// both: the declared fields come through, and an unset optional is ABSENT rather
	// than emitted as '' or null.
	it('(d) returns relation contract fields and omits unset validFrom', async () => {
		await client.callTool({
			name: 'create_entities',
			arguments: { entities: [
				{ name: 'Alice', entityType: 'person', observations: ['a'] },
				{ name: 'Bob', entityType: 'person', observations: ['b'] },
			] },
		});
		await client.callTool({
			name: 'create_relations',
			arguments: { relations: [{ from: 'Alice', to: 'Bob', relationType: 'knows' }] },
		});

		const res = await client.callTool({ name: 'read_graph', arguments: {} });
		const sc = res.structuredContent as {
			relations: Array<Record<string, unknown>>;
		};
		expect(sc.relations.length).toBeGreaterThanOrEqual(1);
		const rel = sc.relations[0];
		expect(rel.from).toBe('Alice');
		expect(rel.to).toBe('Bob');
		expect(rel.relationType).toBe('knows');
		expect(typeof rel.createdAt).toBe('string');
		// Optional-absent contract: no valid-time was set, so the key must not appear.
		expect('validFrom' in rel).toBe(false);
	});

	// ------------------------------------------------------------------
	// (e) create_entities reports a skipped collision through the output schema
	// ------------------------------------------------------------------
	// CreateEntitiesResult's `skipped` array (SkippedEntitySchema) is how a
	// name-collision is surfaced (#58). Creating the same entity twice must report
	// the second as skipped through the SDK-validated structuredContent.
	it('(e) reports a name-collision as skipped in create_entities output', async () => {
		const args = { entities: [{ name: 'Dup', entityType: 'thing', observations: ['x'] }] };
		await client.callTool({ name: 'create_entities', arguments: args });
		const second = await client.callTool({ name: 'create_entities', arguments: args });

		const sc = second.structuredContent as {
			created: Array<unknown>;
			skipped: Array<{ name: string }>;
		};
		expect(sc.created).toHaveLength(0);
		expect(sc.skipped).toHaveLength(1);
		expect(sc.skipped[0].name).toBe('Dup');
	});

	// ------------------------------------------------------------------
	// (f) rerank stays REMOVED from find_precedents' advertised surface
	// ------------------------------------------------------------------
	// The DEF-RR-02 blind gate failed permanently (rerank-on won 3/18), so the
	// param was removed from the MCP boundary on 2026-07-04 (Dustin-approved).
	// This pins the ADVERTISED inputSchema — the binding surface (see the header
	// comment) — so the param can't silently reappear in a refactor. The
	// store-level option remains for programmatic experiments; only the tool
	// surface is closed.
	it('(f) does not advertise a rerank parameter on find_precedents', async () => {
		const tools = await client.listTools();
		const fp = tools.tools.find((t) => t.name === 'find_precedents');
		expect(fp).toBeDefined();
		const inProps = (fp!.inputSchema as { properties?: Record<string, unknown> })?.properties ?? {};
		expect('rerank' in inProps).toBe(false);
		// Positive control: a real param is present, so an empty/missing properties
		// object can't vacuously pass the absence check above.
		expect('minSimilarity' in inProps).toBe(true);
		const outProps = (fp!.outputSchema as { properties?: Record<string, unknown> })?.properties ?? {};
		expect('rerankApplied' in outProps).toBe(false);
		expect('precedents' in outProps).toBe(true);
	});

	// (g) prospective-memory tools are advertised (v1.7.0)
	// ------------------------------------------------------------------
	// The four new tools must appear in tools/list, and
	// check_prospective_triggers must DECLARE vectorSearchEnabled in its
	// advertised outputSchema — that flag is the caller's only signal that an
	// empty `fired` came from a degraded run rather than "no matches", so it has
	// to be part of the discovered contract (the SDK does not add undeclared keys
	// for the client, so an undeclared flag would be invisible at discovery).
	it('(g) advertises the four prospective-memory tools with their output contracts', async () => {
		const tools = await client.listTools();
		const names = tools.tools.map((t) => t.name);
		for (const n of ['set_prospective_trigger', 'check_prospective_triggers', 'list_prospective_triggers', 'delete_prospective_triggers']) {
			expect(names).toContain(n);
		}
		const check = tools.tools.find((t) => t.name === 'check_prospective_triggers');
		const checkOut = (check!.outputSchema as { properties?: Record<string, unknown> })?.properties ?? {};
		expect('vectorSearchEnabled' in checkOut).toBe(true);
		expect('fired' in checkOut).toBe(true);
		// set_prospective_trigger advertises the trigger output object.
		const set = tools.tools.find((t) => t.name === 'set_prospective_trigger');
		const setOut = (set!.outputSchema as { properties?: Record<string, unknown> })?.properties ?? {};
		expect('trigger' in setOut).toBe(true);
	});

	// (h) search_nodes shows part of each entity, within a size budget
	// ------------------------------------------------------------------
	// Tested through the tool because that is where the failure was: `limit` caps
	// entities, so one entity with hundreds of observations produced a response
	// that clients refused.
	const searchNodes = async (args: Record<string, unknown>) =>
		(await client.callTool({ name: 'search_nodes', arguments: args })).structuredContent as unknown as ShapedSearchResult;

	it.each(['recency', 'relevance'])('(h) shows three observations of a large entity, the matching row first (%s)', async (orderBy) => {
		const filler = Array.from({ length: 400 }, (_, i) => `row ${i} ${'x'.repeat(190)}`);
		await store.createEntities([
			{ name: 'hub', entityType: 'note', observations: [`the needle ${'z'.repeat(400)}`, ...filler.slice(0, 99)] },
		]);
		await store.addObservations([{ entityName: 'hub', contents: filler.slice(99) }]);

		const out = await searchNodes({ query: 'needle', limit: 5, orderBy });
		const hub = out.entities[0];
		expect(hub.observations).toHaveLength(3);
		expect(hub.observations[0].content).toContain('the needle');
		expect(hub.observationCount).toBe(401);
		expect(hub.unshownHints).toHaveLength(10);
		expect(hub.unshownCounts).toEqual({ unclassified: 388 });
	});

	it('(h) returns an entity with few observations exactly as the store built it', async () => {
		await store.createEntities([{ name: 'tiny', entityType: 'note', observations: ['only row'] }]);
		const expected = await store.searchNodes('tiny', undefined, { limit: 5 });
		expect(await searchNodes({ query: 'tiny', limit: 5 })).toEqual(expected);
	});

	it('(h) uses a stored summary as the hint, and leaves open_nodes unchanged', async () => {
		await store.createEntities([{ name: 'e', entityType: 'note', observations: ['needle 1', 'needle 2', 'needle 3', 'other text'] }]);
		await store.setObservationMetadata([{ entityName: 'e', content: 'other text', summary: 'short form' }]);
		const out = await searchNodes({ query: 'needle', limit: 5 });
		expect(out.entities[0].unshownHints).toEqual([expect.stringMatching(/^\d{4}-\d\d-\d\d \[unclassified\] summary: short form$/)]);
		const opened = await client.callTool({ name: 'open_nodes', arguments: { names: ['e'] } });
		const all = (opened.structuredContent as { entities: { observations: object[] }[] }).entities[0].observations;
		expect(all).toHaveLength(4);
		for (const o of all) expect(o).not.toHaveProperty('summary');
	});

	/**
	 * Gives the current store a vector table and a stand-in for the embedding model,
	 * so semantic matching runs without loading the real one. Every observation
	 * containing "near" points almost the same way as any query; the rest point away.
	 * It writes to private members because MEMORY_VECTOR_SEARCH=off, which the fast
	 * suite needs, leaves no public way to turn vectors on.
	 */
	const useFakeVectors = async () => {
		const sqliteVec = await import('sqlite-vec');
		const internals = store as unknown as {
			db: import('better-sqlite3').Database; vecTableExists: boolean; vectorSearchOff: boolean; embeddingPipeline: unknown;
		};
		sqliteVec.load(internals.db);
		internals.db.exec('CREATE VIRTUAL TABLE vec_observations USING vec0(observation_id TEXT, embedding float[2] distance_metric=cosine)');
		const rows = internals.db.prepare('SELECT id, content FROM observations').all() as { id: number; content: string }[];
		const insert = internals.db.prepare('INSERT INTO vec_observations (observation_id, embedding) VALUES (?, ?)');
		rows.forEach((r, i) => insert.run(String(r.id), Buffer.from(new Float32Array(r.content.includes('near') ? [1, i / 1000] : [-1, 0]).buffer)));
		internals.vecTableExists = true;
		internals.vectorSearchOff = false; // this suite runs with MEMORY_VECTOR_SEARCH=off
		internals.embeddingPipeline = { state: { status: 'ready' }, embed: async () => new Float32Array([1, 0]) };
	};

	it('(h) counts the semantic matches that did not fit the page', async () => {
		await store.createEntities([
			...[1, 2, 3].map(i => ({ name: `s${i}`, entityType: 'note', observations: [`near ${i}`] })),
			{ name: 't', entityType: 'note', observations: ['the plain words'] },
		]);
		await useFakeVectors();
		const byMeaning = await searchNodes({ query: 'zebra', limit: 2 });
		expect(byMeaning.entities.map(e => e.name).sort()).toEqual(['s1', 's2']);
		expect(byMeaning.nextCursor).toBeNull();
		expect(byMeaning.totalCount).toBe(4);
		// A text match that fills the page must not hide that others were found.
		const byText = await searchNodes({ query: 'plain words', limit: 1 });
		expect(byText.entities.map(e => e.name)).toEqual(['t']);
		expect(byText.totalCount).toBe(4); // the text match plus the three found by meaning
	});

	it.each([undefined, 'relevance'])('(h) finds a row of the requested project behind 30 nearer ones of another (order %s)', async (orderBy) => {
		await store.createEntities(Array.from({ length: 30 }, (_, i) => ({ name: `o${i}`, entityType: 'note', observations: [`near ${i}`] })), 'other');
		await store.createEntities([{ name: 'mine', entityType: 'note', observations: ['far away'] }], 'own');
		await useFakeVectors();
		for (const limit of [undefined, 1]) {
			const out = await searchNodes({ query: 'zebra stripes', projectId: 'own', orderBy, ...(limit ? { limit } : {}) });
			expect(out.entities.map(e => e.name)).toEqual(['mine']);
			expect(out).not.toHaveProperty('rankingDegraded');
		}
	});

	it.each([undefined, 'relevance'])('(h) looks equally far at every limit (order %s)', async (orderBy) => {
		// 150 nearer rows of one entity stand before the only row of the other. The size
		// retry asks again with a smaller limit, so a limit that also set how far to look
		// would lose entities the first try had found. With a filter the search goes past
		// the 150, without one it does not; what matters is that the limit changes neither.
		await store.createEntities([
			{ name: 'crowd', entityType: 'note', observations: Array.from({ length: 150 }, (_, i) => `near ${i}`) },
			{ name: 'alone', entityType: 'note', observations: ['far away'] },
		]);
		await useFakeVectors();
		for (const limit of [1, 40, 100]) {
			expect((await searchNodes({ query: 'zebra stripes', orderBy, limit })).totalCount, `limit ${limit}`).toBe(1);
			expect((await searchNodes({ query: 'zebra stripes', orderBy, limit, projectId: 'any' })).totalCount, `limit ${limit}, filtered`).toBe(2);
		}
	});

	it('(h) puts the entity that the query names first, and paging still reaches every other one', async () => {
		// "own-name" was updated longest ago; five newer entities mention it.
		const names = ['Own-Name', ...Array.from({ length: 5 }, (_, i) => `mentions${i}`)];
		const internals = store as unknown as { db: import('better-sqlite3').Database };
		for (const [i, name] of names.entries()) {
			await store.createEntities([{ name, entityType: 'note', observations: [i === 0 ? 'the thing itself' : `about own-name ${i}`] }]);
			internals.db.prepare('UPDATE entities SET updated_at = ? WHERE name = ?').run(`2026-01-0${i + 1}T00:00:00.000Z`, name);
		}
		for (const limit of [1, 2, 4, 6, 12]) {
			const seen: string[] = [];
			let cursor: string | undefined;
			for (let page = 0; page < 10; page++) {
				const out = await searchNodes({ query: 'own-name', limit, ...(cursor ? { cursor } : {}) });
				expect(out.entities.length, `limit ${limit}`).toBeLessThanOrEqual(limit);
				expect(out.totalCount, `limit ${limit}`).toBe(6);
				seen.push(...out.entities.map(e => e.name));
				if (!out.nextCursor) break;
				cursor = out.nextCursor;
			}
			expect(seen[0], `limit ${limit}`).toBe('Own-Name');
			expect(seen, `limit ${limit}`).toEqual(['Own-Name', 'mentions4', 'mentions3', 'mentions2', 'mentions1', 'mentions0']);
		}
	});

	it('(h) does not lose a semantic match to a named entity that was already shown', async () => {
		await store.createEntities(['target', 'a', 'b'].map(name => ({ name, entityType: 'note', observations: [`${name} says target`] })));
		await store.createEntities([{ name: 'by-meaning', entityType: 'note', observations: ['near'] }]);
		(store as unknown as { db: import('better-sqlite3').Database }).db.exec("UPDATE entities SET updated_at = '2020-01-01T00:00:00.000Z' WHERE name = 'target'");
		await useFakeVectors();
		const first = await searchNodes({ query: 'target', limit: 2 });
		const second = await searchNodes({ query: 'target', limit: 2, cursor: first.nextCursor! });
		expect([...first.entities, ...second.entities].map(e => e.name).sort()).toEqual(['a', 'b', 'by-meaning', 'target']);
	});

	it('(h) pages one by one without repeats when no entity has that name', async () => {
		await store.createEntities(['a', 'b', 'c'].map(name => ({ name, entityType: 'note', observations: ['needle'] })));
		const seen: string[] = [];
		let cursor: string | undefined;
		for (let page = 0; page < 10; page++) {
			const out = await searchNodes({ query: 'needle', limit: 1, ...(cursor ? { cursor } : {}) });
			seen.push(...out.entities.map(e => e.name));
			if (!out.nextCursor) break;
			cursor = out.nextCursor;
		}
		expect(seen.sort()).toEqual(['a', 'b', 'c']);
	});

	it('(h) does not put a named entity first when a filter rules it out', async () => {
		await store.createEntities([{ name: 'own-name', entityType: 'note', observations: ['x'] }], 'elsewhere');
		await store.createEntities([{ name: 'm', entityType: 'note', observations: ['about own-name'] }], 'here');
		expect((await searchNodes({ query: 'own-name', projectId: 'here', limit: 1 })).entities.map(e => e.name)).toEqual(['m']);
		expect((await searchNodes({ query: 'own-name', memoryType: 'decision', limit: 1 })).entities).toEqual([]);
	});

	it('(h) finds a row that existed at a past date behind 150 nearer ones written since', async () => {
		await store.createEntities([
			{ name: 'since', entityType: 'note', observations: Array.from({ length: 150 }, (_, i) => `near ${i}`) },
			{ name: 'then', entityType: 'note', observations: ['far away'] },
		]);
		const internals = store as unknown as { db: import('better-sqlite3').Database };
		internals.db.exec("UPDATE entities SET created_at = '2020-01-01T00:00:00.000Z' WHERE name = 'then'");
		internals.db.exec("UPDATE observations SET created_at = '2020-01-01T00:00:00.000Z' WHERE content = 'far away'");
		await useFakeVectors();
		const out = await searchNodes({ query: 'zebra stripes', asOf: '2021-01-01T00:00:00.000Z' });
		expect(out.entities.map(e => e.name)).toEqual(['then']);
	});

	it.each([undefined, 'relevance'])('(h) says so when the search by meaning did not run (order %s)', async (orderBy) => {
		await store.createEntities([{ name: 'e', entityType: 'note', observations: ['near'] }]);
		await useFakeVectors();
		const internals = store as unknown as { embeddingPipeline: unknown; vectorSearchOff: boolean };
		const embed = async () => new Float32Array([1, 0]);
		const broken = {
			loading: { state: { status: 'loading' }, embed },
			failed: { state: { status: 'failed' }, embed },
			'embed returns null': { state: { status: 'ready' }, embed: async () => null },
			'embed throws': { state: { status: 'ready' }, embed: async () => { throw new Error('test'); } },
		};
		for (const [name, pipeline] of Object.entries(broken)) {
			internals.embeddingPipeline = pipeline;
			expect((await searchNodes({ query: 'zebra', orderBy })).rankingDegraded, name).toEqual(['vector']);
		}
		// The vector extension did not load: nothing is loading or has failed, but it was wanted.
		internals.embeddingPipeline = { state: { status: 'unavailable' }, embed };
		expect((await searchNodes({ query: 'zebra', orderBy })).rankingDegraded, 'no extension').toEqual(['vector']);
		// Vector search that is switched off is a choice, not a fault, so it is not reported.
		internals.vectorSearchOff = true;
		expect(await searchNodes({ query: 'zebra', orderBy })).not.toHaveProperty('rankingDegraded');
	});

	it('(h) shows the row that full-text search found, not only newer ones', async () => {
		await store.createEntities([{ name: 'e', entityType: 'note', observations: ['Voil\u00e0', 'one', 'two', 'three'] }]);
		const internals = store as unknown as { db: import('better-sqlite3').Database };
		internals.db.prepare("UPDATE observations SET created_at = '2020-01-01T00:00:00.000Z' WHERE content LIKE 'Voil%'").run();
		const out = await searchNodes({ query: 'voila', orderBy: 'relevance' });
		expect(out.entities[0].observations[0].content).toBe('Voil\u00e0');
	});

	it.each([undefined, 'relevance'])('(h) shortens the page when the entities alone are too large (order %s)', async (orderBy) => {
		const names = Array.from({ length: 100 }, (_, i) => `n${String(i).padStart(3, '0')}${'x'.repeat(396)}`);
		await store.createEntities(names.map(name => ({ name, entityType: 'note', observations: [] })));
		const first = await searchNodes({ query: 'note', limit: 100, orderBy });
		expect(JSON.stringify(first).length).toBeLessThanOrEqual(SEARCH_RESULT_CHAR_BUDGET);
		expect(first.entities.length).toBeGreaterThan(20);
		expect(first.totalCount).toBe(100);
		if (orderBy) return;
		// Following the cursor still reaches every entity exactly once.
		const seen = first.entities.map(e => e.name);
		let cursor = first.nextCursor;
		for (let pages = 0; cursor && pages < 10; pages++) {
			const next = await searchNodes({ query: 'note', limit: 100, cursor });
			seen.push(...next.entities.map(e => e.name));
			cursor = next.nextCursor;
		}
		expect(cursor).toBeNull();
		expect(seen.sort()).toEqual(names);
	});

	it('(h) keeps both copies of a full answer within what clients show', async () => {
		await store.createEntities(Array.from({ length: 40 }, (_, i) => (
			{ name: `e${i}`, entityType: 'note', observations: Array.from({ length: 20 }, (_, k) => `needle ${i}-${k} ${'x'.repeat(400)}`) })));
		const res = await client.callTool({ name: 'search_nodes', arguments: { query: 'needle', limit: 40 } });
		const text = (res.content as { text: string }[])[0].text;
		// Codex cuts tool output at about 40,000 characters; Claude Code allows more.
		expect(text.length).toBeLessThan(38_000);
		expect(JSON.parse(text)).toEqual(res.structuredContent);
		expect(text.length).toBeGreaterThan(30_000); // positive control: the answer really was full
	});

	it('(h) returns twelve entities when no limit is given, and a cursor to the rest', async () => {
		await store.createEntities(Array.from({ length: 15 }, (_, i) => ({ name: `e${i}`, entityType: 'note', observations: ['needle'] })));
		const first = await searchNodes({ query: 'needle' });
		expect(first.entities).toHaveLength(12);
		expect(first.totalCount).toBe(15);
		const rest = await searchNodes({ query: 'needle', cursor: first.nextCursor });
		expect(rest.entities).toHaveLength(3);
		expect(rest.nextCursor).toBeNull();
	});

	it('(h) ranks rows of the requested type first', async () => {
		await store.createEntities([{ name: 'e', entityType: 'note', observations: ['needle 1', 'needle 2', 'needle 3', 'a needle rule'] }]);
		await store.setObservationMetadata([{ entityName: 'e', content: 'a needle rule', memoryType: 'procedure' }]);
		const out = await searchNodes({ query: 'needle', memoryType: 'procedure' });
		expect(out.entities[0].observations[0].content).toBe('a needle rule');
	});

	it('(h) declares the added fields, which the advertised schema would otherwise forbid', async () => {
		const tool = (await client.listTools()).tools.find((t) => t.name === 'search_nodes');
		const schema = tool!.outputSchema as unknown as {
			additionalProperties?: boolean;
			properties: Record<string, { items?: { properties: Record<string, unknown> } }>;
		};
		expect(schema.additionalProperties).toBe(false);
		expect(schema.properties).toHaveProperty('relationsOmitted');
		expect(Object.keys(schema.properties.entities.items!.properties))
			.toEqual(expect.arrayContaining(['observationCount', 'unshownHints', 'unshownMatches', 'unshownCounts']));
	});

	it('(i) open_nodes pages through an entity that is too large for one answer', async () => {
		await store.createEntities([{ name: 'big', entityType: 'note', observations: Array.from({ length: 90 }, (_, i) => `row ${i} ${'x'.repeat(900)}`) }]);
		const open = async (args: Record<string, unknown>) => client.callTool({ name: 'open_nodes', arguments: args });
		const seen: string[] = [];
		let cursor: string | undefined;
		for (let page = 0; page < 20; page++) {
			const result = await open({ names: ['big'], ...(cursor ? { cursor } : {}) });
			const text = (result.content as { text: string }[])[0].text;
			expect(text.length).toBeLessThanOrEqual(36_000);
			expect(JSON.parse(text)).toEqual(result.structuredContent);
			const [big] = (result.structuredContent as { entities: { observations: { content: string }[]; nextCursor?: string }[] }).entities;
			seen.push(...big.observations.map(o => o.content));
			cursor = big.nextCursor;
			if (!cursor) break;
		}
		expect(seen).toHaveLength(90);
		expect(new Set(seen).size).toBe(90);
		// With asOf every page shows the same state, also when a row is replaced in between.
		const asOf = new Date(Date.now() + 1000).toISOString();
		const before = (await open({ names: ['big'], asOf })).structuredContent as { entities: { observations: { content: string }[]; nextCursor?: string }[] };
		await new Promise(resolve => setTimeout(resolve, 1100));
		const last = `row 0 ${'x'.repeat(900)}`;
		await store.supersedeObservations([{ entityName: 'big', oldContent: last, newContent: 'replaced' }]);
		const snapshot = before.entities[0].observations.map(o => o.content);
		for (let next = before.entities[0].nextCursor; next;) {
			const { entities: [page] } = (await open({ names: ['big'], asOf, cursor: next })).structuredContent as typeof before;
			snapshot.push(...page.observations.map(o => o.content));
			next = page.nextCursor;
		}
		expect(snapshot).toHaveLength(90);
		expect(snapshot).toContain(last);
		// A cursor goes with one name, and a made-up one is refused, not read as "no more".
		const { nextCursor } = ((await open({ names: ['big'] })).structuredContent as { entities: { nextCursor: string }[] }).entities[0];
		expect((await open({ names: ['big', 'other'], cursor: nextCursor })).isError).toBe(true);
		expect((await open({ names: ['big'], cursor: 'nonsense' })).isError).toBe(true);
	});
});
