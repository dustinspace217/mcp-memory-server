#!/usr/bin/env node

// index.ts -- MCP server entry point. Registers tools, wires store, starts transport.
// All data types live in types.ts; the sole live storage backend is sqlite-store.ts.
// Store selection (StoreConfig, ensureMemoryFilePath) lives here because it's an
// entry-point concern -- resolving the storage path and honoring the one-time
// .jsonl -> SQLite upgrade (the JSONL backend itself was retired in v1.6.0).

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import path from 'path';
import { promises as fs } from 'fs';
import { fileURLToPath } from 'url';
import type { GraphStore } from './types.js';
import { migrateJsonToJsonl } from './jsonl-reader.js';
import { RELATION_TYPE_GUIDANCE } from './relation-types.js';
import { SqliteStore } from './sqlite-store.js';
import { normalizeEntityName } from './normalize-name.js';
import { OPEN_CURSOR_PATTERN, SEARCH_RESULT_CHAR_BUDGET, shapeOpenedNodes, shapeSearchResult, type ShapedSearchResult } from './result-budget.js';
// Cosine gates are model-geometry-coupled and env-overridable (see embedding.ts);
// the tool schemas quote/default from the resolved values so the advertised
// numbers can never drift from the enforced ones.
import { SIMILAR_THRESHOLD, DUPLICATE_THRESHOLD, PRECEDENT_FLOOR, TRIGGER_THRESHOLD } from './embedding.js';

// --- Store configuration ---
// Determines which backend to use and where to store data.

/** Configuration returned by ensureMemoryFilePath() -- resolves the SQLite path.
 *  storeType is always 'sqlite' since the v1.6.0 JSONL-backend retirement; it's
 *  kept as a single-value field rather than dropped so the shape stays stable for
 *  any external caller reading the config, and so re-adding a backend later is a
 *  narrowing change, not a shape change. */
export type StoreConfig = { path: string; storeType: 'sqlite' };

// Default memory file path, used when MEMORY_FILE_PATH env var is not set.
// Points to memory.db alongside the compiled script in dist/.
export const defaultMemoryPath = path.join(
  path.dirname(fileURLToPath(import.meta.url)),
  'memory.db'
);

/**
 * Resolves the memory storage configuration from the MEMORY_FILE_PATH env var.
 * Determines the store type from the file extension and handles legacy migrations.
 *
 * Selection logic:
 * - .jsonl extension -> one-time upgrade only: if the file exists, serve SQLite
 *   from the sibling .db and let SqliteStore.init() migrate the .jsonl into it
 *   (renaming it .bak). If no file exists there, throw — the JSONL backend was
 *   retired in v1.6.0 and there is nothing to migrate.
 * - .db or .sqlite extension -> SQLite store
 * - Other extension -> throws with helpful message
 * - No env var -> defaults to memory.db (SQLite)
 *
 * @returns StoreConfig with the resolved SQLite path
 * @throws Error if MEMORY_FILE_PATH has an unrecognized extension, or points at a
 *         .jsonl path with no file behind it (retired backend, nothing to migrate)
 */
export async function ensureMemoryFilePath(): Promise<StoreConfig> {
  const scriptDir = path.dirname(fileURLToPath(import.meta.url));

  if (process.env.MEMORY_FILE_PATH) {
    const envPath = path.isAbsolute(process.env.MEMORY_FILE_PATH)
      ? process.env.MEMORY_FILE_PATH
      : path.join(scriptDir, process.env.MEMORY_FILE_PATH);

    if (envPath.endsWith('.jsonl')) {
      // The JSONL backend is retired (v1.6.0). A .jsonl path is honored ONLY as a
      // one-time upgrade: run the legacy memory.json -> memory.jsonl hop, then, if
      // a .jsonl file actually exists, hand back the sibling .db path — SqliteStore
      // .init() finds the .jsonl, migrates it, and renames it .bak (see its init()).
      await migrateJsonToJsonl(scriptDir, envPath);
      const jsonlExists = await fs.access(envPath).then(() => true).catch(() => false);
      if (!jsonlExists) {
        // Nothing to migrate. Rather than silently create an empty SQLite DB under
        // a .jsonl-derived name (confusing and un-greppable), fail loudly with the
        // fix — "every error tells the user what went wrong."
        throw new Error(
          `MEMORY_FILE_PATH="${process.env.MEMORY_FILE_PATH}" points at a .jsonl file, but the ` +
          `JSONL storage backend was retired in v1.6.0 and no file exists there to migrate. ` +
          `Set MEMORY_FILE_PATH to a .db path (e.g. memory.db) to use SQLite storage.`
        );
      }
      // Swap .jsonl -> .db; the sibling-file migration in SqliteStore.init() does the rest.
      const dbPath = envPath.replace(/\.jsonl$/, '.db');
      return { path: dbPath, storeType: 'sqlite' };
    }
    if (envPath.endsWith('.db') || envPath.endsWith('.sqlite')) {
      return { path: envPath, storeType: 'sqlite' };
    }
    throw new Error(
      `Unsupported file extension for MEMORY_FILE_PATH: "${process.env.MEMORY_FILE_PATH}". ` +
      `Use .db or .sqlite for SQLite storage.`
    );
  }

  // No env var -- default to SQLite
  return { path: defaultMemoryPath, storeType: 'sqlite' };
}

// Re-export types that tests and external consumers may need
export { type Observation, type Entity, type Relation, type RelationInput, type KnowledgeGraph, type CreateEntitiesResult, type SkippedEntity, type PaginationParams, type PaginatedKnowledgeGraph, InvalidCursorError } from './types.js';
export { normalizeObservation } from './jsonl-reader.js';
export { SqliteStore } from './sqlite-store.js';

// Module-level store reference -- initialized in main(), used by all tool handlers
let store: GraphStore;

// --- Zod schemas for MCP tool input/output validation ---
// Input schemas accept plain strings for observations (server adds timestamps).
// Output schemas return full Observation objects with timestamps.
// String fields have .min(1) to prevent empty values and .max() to bound sizes.

const ObservationSchema = z.object({
  content: z.string().min(1).describe("The content of the observation"),
  createdAt: z.string().describe("ISO 8601 UTC timestamp, or 'unknown' for migrated data"),
  importance: z.number().describe("Importance score 1.0-5.0 (3.0 = medium)"),
  contextLayer: z.enum(['L0', 'L1']).nullable().describe("Context layer: 'L0' = always loaded, 'L1' = session start, null = L2 (on-demand)"),
  memoryType: z.string().nullable().describe("Memory type tag (e.g., 'decision', 'preference', 'fact'). null = unclassified"),
  sourceInstance: z.string().describe("Which Claude Code instance created this observation (e.g., 'fedora', 'windows-mele')"),
  // Valid time (v14) — when the fact was true in the world. Declared so the
  // fields live in the tools/list-advertised contract clients discover fields
  // through. (Verified 2026-07-04: the installed SDK's output validation
  // throws-on-failure but does NOT strip undeclared keys — an earlier comment
  // here claimed stripping; see mcp-server-harness.test.ts's header.)
  validFrom: z.string().optional().describe("VALID-TIME start (set via set_observation_metadata) — present only when set"),
  validUntil: z.string().optional().describe("VALID-TIME end — present only when set"),
  // Provenance (v18) — declared so it's part of the tools/list-advertised
  // contract (the SDK does not strip undeclared keys; verified 2026-07-04).
  sourceRef: z.string().optional().describe("PROVENANCE: where this observation came from (session id, transcript path, URL) — present only when set"),
});

/**
 * Reusable Zod schema for entity name fields supplied to MUTATION tools
 * (create_entities, create_relations, add_observations, supersede_observations).
 *
 * Beyond the basic .min(1)/.max(500) length check, this enforces that the name
 * normalizes to a non-empty identity key. Without this refinement, names like
 * '---' or '. . .' would pass Zod validation but throw inside the store layer
 * when it computes `normalized_name` — producing an opaque
 * "Entity name has no content after normalization" error from the bottom of
 * the call stack instead of a clean validation error at the tool boundary.
 *
 * Idempotent delete tools and read tools deliberately do NOT use this schema —
 * the store layer treats unnormalizable names as "no such entity" and silently
 * skips them, preserving the idempotent delete contract.
 */
const EntityNameInputSchema = z.string().min(1).max(500).refine(
  // refine() runs the predicate after .min/.max pass; returning false makes
  // the field fail validation with the message below.
  (name) => {
    try {
      normalizeEntityName(name);
      return true;
    } catch {
      return false;
    }
  },
  {
    message: "Entity name must contain at least one non-separator character. Names that consist only of whitespace, hyphens, underscores, dots, slashes, backslashes, or colons (e.g. '---', '. . .') are rejected because they collapse to an empty identity key.",
  }
);

const EntityInputSchema = z.object({
  name: EntityNameInputSchema.describe("The name of the entity"),
  entityType: z.string().min(1).max(500).describe("The type of the entity"),
  observations: z.array(z.string().min(1).max(5000)).max(100).describe("An array of observation contents associated with the entity"),
});

const EntityOutputSchema = z.object({
  name: z.string().describe("The name of the entity"),
  entityType: z.string().describe("The type of the entity"),
  observations: z.array(ObservationSchema).describe("An array of observations with content and timestamps"),
  project: z.string().nullable().describe("Project this entity belongs to, or null for global"),
  updatedAt: z.string().describe("ISO 8601 UTC timestamp of last update, or sentinel for legacy data"),
  createdAt: z.string().describe("ISO 8601 UTC timestamp of creation, or sentinel for legacy data"),
});

// Input schema for creating/deleting relations — just the 3 identifying fields.
// Base relation field schema — no .refine() validation. Used for:
//   1. Output schemas (stored data may include historical names that predate validation)
//   2. Idempotent delete operations (unnormalizable names → "no such relation" → skip)
const RelationBaseSchema = z.object({
  from: z.string().min(1).max(500).describe("The name of the entity where the relation starts"),
  to: z.string().min(1).max(500).describe("The name of the entity where the relation ends"),
  relationType: z.string().min(1).max(500).describe("The type of the relation")
});

// Write-path input schema — from / to use EntityNameInputSchema so the boundary
// rejects names that would collapse to an empty identity key inside the store.
// Only used by create_relations (and anywhere else that creates new relations).
const RelationInputSchema = z.object({
  from: EntityNameInputSchema.describe("The name of the entity where the relation starts"),
  to: EntityNameInputSchema.describe("The name of the entity where the relation ends"),
  relationType: z.string().min(1).max(500).describe("The type of the relation"),
  // Valid time (v14): when the relationship was true IN THE WORLD, distinct from
  // the system-managed createdAt/supersededAt (when the DB learned/retired it).
  // Same Z-suffix-only validation as asOf so stored values compare lexicographically.
  validFrom: z.string().datetime({ offset: false }).optional().describe("Optional VALID-TIME start: when the relationship became true in the world (ISO 8601 UTC, Z suffix). Distinct from createdAt (when the database learned it)."),
  validUntil: z.string().datetime({ offset: false }).optional().describe("Optional VALID-TIME end: when the relationship stopped being true in the world (ISO 8601 UTC, Z suffix). Omit for still-true/unknown."),
}).refine(
  // A reversed window (until before from) is always caller error — reject at
  // the boundary rather than storing silent nonsense. Only checkable when both
  // bounds arrive together (Z-suffixed ISO strings compare lexicographically).
  (r) => !r.validFrom || !r.validUntil || r.validFrom <= r.validUntil,
  { message: "validFrom must be <= validUntil" }
);

// Output schema for relations returned by queries — includes system-managed temporal fields.
// createdAt: ISO 8601 UTC when the relation was established (sentinel for legacy data).
// supersededAt: '' = active, ISO timestamp = invalidated.
// Built on RelationBaseSchema (no .refine()) so historical data passes output validation (#57).
const RelationOutputSchema = RelationBaseSchema.extend({
  createdAt: z.string().describe("ISO 8601 UTC timestamp when relation was created, or sentinel for legacy data"),
  supersededAt: z.string().describe("'' = active, ISO timestamp = invalidated"),
  validFrom: z.string().optional().describe("VALID TIME start (when the relationship was true in the world) — present only when the caller set it"),
  validUntil: z.string().optional().describe("VALID TIME end — present only when the caller set it"),
});

// A node reached by get_connected_context. Structure only — no observation content
// (call open_nodes for the full content of a node that matters).
const ConnectedNodeOutputSchema = z.object({
  name: z.string().describe("Canonical display name of the reached entity"),
  entityType: z.string().describe("The entity's type"),
  hopDistance: z.number().describe("Shortest number of edges from the seed (>= 1)"),
  path: z.array(z.string()).describe("Shortest path of display names from the seed to this node (both ends inclusive)"),
});

// A precedent returned by find_precedents: an observation ranked by similarity to the query.
const PrecedentMatchOutputSchema = z.object({
  entityName: z.string(),
  observationId: z.string(),
  content: z.string(),
  similarity: z.number().describe("Cosine similarity to the query, 0..1"),
  importance: z.number(),
  memoryType: z.string().nullable(),
  contextLayer: z.string().nullable(),
  createdAt: z.string(),
});

// Optional project scope for filtering tools. Omit to operate globally.
// .trim() strips whitespace BEFORE .min(1) checks length, so whitespace-only
// inputs like " " or "\t" are rejected instead of silently becoming global scope.
const ProjectIdSchema = z.string().trim().min(1).max(500)
  .describe("Project scope for filtering. Omit for global/unscoped.")
  .optional();

// Provenance pointer (v1.7.0) accepted by the write tools. Stored verbatim on
// every observation the call creates; record-only (no query filtering). ≤200
// chars — long enough for a session id, transcript path, or URL, short enough
// that it can't become a second content field.
const SourceRefInputSchema = z.string().min(1).max(200)
  .describe("Optional provenance: where these observations came from (session id, transcript path, URL, doc ref). Stored verbatim, surfaced in reads/entity_timeline.")
  .optional();

// Canonical memory-type vocabulary. `memory_type` is free-form at the schema level (TEXT, no CHECK
// constraint — any string writes fine), so this list is ONLY a read-time hint: when a memoryType
// filter returns nothing AND the value isn't in this list, the tool appends a "did you mean one of
// these?" note to catch typos. Single-sourced here (was duplicated inline in two handlers) so the
// two hint sites can never drift. `introspective` / `narrative` / `relational` were added 2026-06-03
// for the experiential-texture continuity work (Phase 7): `introspective` = first-person Claude
// stance about a conversation; `narrative` / `relational` = experiential register / working dynamic.
const KNOWN_MEMORY_TYPES = ['decision', 'procedure', 'architecture', 'problem', 'preference', 'status', 'fact', 'emotional', 'introspective', 'narrative', 'relational'];

/**
 * Normalizes a projectId input: trims whitespace, lowercases, and converts
 * empty/undefined to undefined (so the store treats it as global).
 * Called in tool handlers before passing to store methods.
 *
 * @param projectId - Raw projectId string from tool input, may be undefined
 * @returns Cleaned lowercase string, or undefined if input was empty/missing
 */
export function normalizeProjectId(projectId?: string): string | undefined {
  if (!projectId) return undefined;
  // trim() removes surrounding whitespace; toLowerCase() ensures
  // "MyProject" and "myproject" map to the same scope;
  // normalize('NFC') collapses Unicode equivalents (e.g., NFD "cafe\u0301"
  // and NFC "caf\u00e9" both become "café") so macOS (NFD) and Linux (NFC)
  // path-derived project names map to the same scope.
  const normalized = projectId.trim().toLowerCase().normalize('NFC');
  return normalized || undefined;
}

// Schema for entities that were skipped during create_entities (name collision).
// existingName reports which display form the input collided with — important when
// the input was a surface variant (e.g. 'Dustin-Space' → collides with 'dustin-space').
// Declared so the field is part of the advertised output contract (issue #58 was a
// field vanishing from MCP output; whatever that era's mechanism, today's verified
// SDK does not strip undeclared keys — the declaration is the contract, not a filter).
const SkippedEntitySchema = z.object({
  name: z.string(),
  existingProject: z.string().nullable(),
  existingName: z.string().optional(),
});

// Pagination output schema — included in read_graph and search_nodes responses.
// Plain object (not z.object()) because registerTool's outputSchema expects { [key]: ZodType }.
const PaginatedOutputSchema = {
  entities: z.array(EntityOutputSchema),
  // Either-endpoint relations (v1.4.0 coverage fix — this block previously
  // documented the OPPOSITE page-local contract; the 2026-06-08 incident it
  // described, a consolidation agent creating 36 false-orphan edges from an
  // incomplete list, is exactly what the fix retires): a relation is included
  // when it TOUCHES a returned entity. The partner endpoint may not be in this
  // response (it's a name — open_nodes it for content); a spanning relation
  // appears on each endpoint's page, so dedup on (from, to, relationType) when
  // unioning; the deduped union across all read_graph pages IS the complete
  // active relation set (verified 496/496 on a live-DB copy). Project-scoped
  // calls exclude cross-project relations, filtered against the whole
  // project + global entity set. (openNodes-with-projectId also excludes
  // cross-project relations, though via its own narrower filter — both
  // endpoints within the OPENED result set, not the project-wide set.)
  relations: z.array(RelationOutputSchema).describe("Every relation TOUCHING a returned entity (either-endpoint). The partner endpoint may not be in this response — it's a name; open_nodes it for content. A spanning relation appears on each endpoint's page: dedup on from+to+relationType when unioning, and the deduped union across all read_graph pages is the COMPLETE active relation set. With projectId, cross-project relations are excluded."),
  nextCursor: z.string().nullable().describe("Cursor for the next page, or null if this is the last page"),
  totalCount: z.number().describe("Total number of matching entities across all pages"),
  // Declared so the degradation flag is part of the tools/list-advertised
  // contract — a caller can only know to look for a signal the schema names.
  // (Verified 2026-07-04: the SDK does NOT strip undeclared structuredContent
  // keys — an earlier version of this comment claimed key-stripping semantics.)
  rankingDegraded: z.array(z.enum(['fts', 'vector'])).optional().describe("Present only when part of the search did not run this time: 'vector' = the search by meaning failed or its model was still loading; 'fts' = the full-text search failed (relevance order only). The answer can then MISS entities that exist, so repeat the search. If it is still there after a minute, that part is probably down for as long as this server runs: search for single words, and do not conclude that something is not recorded. 'vector' is not set when vector search is configured off."),
};

// search_nodes output: the paginated shape plus the fields shapeSearchResult adds
// for observations and relations it does not return in full. They are declared
// because the advertised schema does not allow undeclared keys.
const SearchOutputSchema = {
  ...PaginatedOutputSchema,
  entities: z.array(EntityOutputSchema.extend({
    observations: z.array(ObservationSchema).describe("At most three observations in full, the ones matching the query first. When the query is only the entity's name or whole words of it: the newest first."),
    observationCount: z.number().optional().describe("How many active observations the entity has. Present only when some are not shown in full."),
    unshownHints: z.array(z.string()).optional().describe("One line each for up to ten of the observations not shown in full, those that matched the query or have the requested memoryType first, then the newest: 'date [memoryType] opening words', with '(until date)' if it has an end date and 'summary:' if the words are a stored summary. A hint is not the observation: never pass one as oldContent or contents to a tool that changes memory; read the full text first."),
    unshownMatches: z.number().optional().describe("How many of the observations not shown in full matched the query by text or by meaning (and have the requested memoryType, if one was given), whether hinted or only counted. Present only when there are some, and never when the query is only the entity's name or whole words of it."),
    unshownCounts: z.record(z.number()).optional().describe("How many further observations are neither shown nor hinted, by memoryType"),
  })),
  relations: z.array(RelationOutputSchema).describe("Relations touching a returned entity, SUPERSEDES first; some are left out when relationsOmitted is present. The partner endpoint may not be in this response: it is a name. With projectId, cross-project relations are excluded."),
  relationsOmitted: z.number().optional().describe("Present only when relations were left out to keep the result readable: how many. get_connected_context with maxHops 1 lists those of a single entity (50 neighbours unless maxNodes says more)."),
  totalCount: z.number().describe("Matching entities found, returned or not. When it is larger than what you received over all pages and nextCursor is null, the rest did not fit: raise the limit, use more specific words, or in relevance order switch to the default order and its cursor. It is a minimum: the search by meaning reads only the nearest observations, so an equal number does not prove that nothing else exists. With asOf, observations replaced since that date are found only by exact text, not by meaning: try single words, or entity_timeline for one entity."),
};

const server = new McpServer({
  name: "memory-server",
  version: "1.8.1",
});

/**
 * TEST-ONLY seam (Issue #81): wires a store into the module-level handlers and
 * returns the already-registered McpServer so an in-process harness can drive
 * the REAL tools through the REAL Zod schemas over a linked InMemoryTransport.
 * Production entry (main) never calls this; it assigns `store` directly.
 *
 * Why a seam at all: every tool handler below closes over the module-level
 * `store` (line 81) and is registered at import time. The only way to exercise
 * those exact handlers -- and the SDK's output-schema validation, which STRIPS
 * any response key not declared in outputSchema -- is to point `store` at a
 * test instance and connect the same `server`. Returning `server` (rather than
 * re-creating one) is deliberate: the tools are bound to THIS instance, so the
 * harness must connect this one.
 */
export function wireForTesting(s: GraphStore): McpServer {
  store = s;
  return server;
}

server.registerTool(
  "create_entities",
  {
    title: "Create Entities",
    description: "Create multiple new entities in the knowledge graph",
    inputSchema: {
      entities: z.array(EntityInputSchema).max(100),
      projectId: ProjectIdSchema,
      sourceRef: SourceRefInputSchema,
    },
    outputSchema: {
      created: z.array(EntityOutputSchema),
      skipped: z.array(SkippedEntitySchema),
    }
  },
  async ({ entities, projectId, sourceRef }) => {
    // normalizeProjectId lowercases and trims; undefined = global scope
    const result = await store.createEntities(entities, normalizeProjectId(projectId), sourceRef);

    // Build a human-readable summary before the JSON payload (#31).
    // When all entities are skipped (name collisions), the caller needs
    // a clear signal — raw JSON with created:[] is easy to miss.
    let summary: string;
    if (result.created.length === 0 && result.skipped.length > 0) {
      summary = `All ${result.skipped.length} entities already exist (skipped). No new entities were created.\n\n`;
    } else if (result.skipped.length > 0) {
      summary = `Created ${result.created.length} entities. Skipped ${result.skipped.length} (already exist).\n\n`;
    } else {
      summary = `Created ${result.created.length} entities.\n\n`;
    }

    return {
      content: [{ type: "text" as const, text: summary + JSON.stringify(result, null, 2) }],
      structuredContent: { created: result.created, skipped: result.skipped }
    };
  }
);

server.registerTool(
  "create_relations",
  {
    title: "Create Relations",
    description: "Create multiple new relations between entities in the knowledge graph. Relations should be in active voice. NOTE: relationType spellings are canonicalized on write — case/separator variants of the core vocabulary or of an existing active type are stored under the existing spelling (the returned relationType shows what was stored); genuinely novel types store verbatim. Deduplication is by (from, to, relationType) only: a relation differing solely in validFrom/validUntil from an existing active one is silently skipped (absent from the result array) — to attach or change valid time on an existing relation, invalidate_relations it first, then re-create it with the valid-time fields. " + RELATION_TYPE_GUIDANCE,
    inputSchema: { relations: z.array(RelationInputSchema).max(100) },
    outputSchema: { relations: z.array(RelationOutputSchema) }
  },
  async ({ relations }) => {
    const result = await store.createRelations(relations);
    return {
      content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
      structuredContent: { relations: result }
    };
  }
);

server.registerTool(
  "add_observations",
  {
    title: "Add Observations",
    description: "Add new observations to existing entities in the knowledge graph",
    inputSchema: {
      observations: z.array(z.object({
        // EntityNameInputSchema rejects names that would collapse to empty (e.g. '---')
        // at the boundary, so the store layer never sees them.
        entityName: EntityNameInputSchema.describe("The name of the entity to add the observations to"),
        contents: z.array(z.string().min(1).max(5000)).max(100).describe("An array of observation contents to add"),
        importances: z.array(z.number().min(1).max(5)).max(100).optional()
          .describe("Parallel array of importance scores (1.0-5.0) matching contents. Omit for default 3.0."),
        contextLayers: z.array(z.enum(['L0', 'L1']).nullable()).max(100).optional()
          .describe("Parallel array of context layers matching contents. 'L0' = always loaded, 'L1' = session start, null = on-demand (L2). Omit for default null."),
        memoryTypes: z.array(z.string().min(1).max(50).nullable()).max(100).optional()
          .describe("Parallel array of memory type tags matching contents. Recommended: 'decision','preference','fact','problem','milestone','emotional'. null = unclassified. Omit for default null."),
      })).max(100),
      sourceRef: SourceRefInputSchema,
    },
    outputSchema: {
      results: z.array(z.object({
        entityName: z.string(),
        addedObservations: z.array(ObservationSchema),
        similarExisting: z.array(z.object({
          content: z.string(),
          similarity: z.number(),
        })).optional().describe(`Semantically similar existing observations (cosine > ${SIMILAR_THRESHOLD}). Present when embedding model is ready.`),
      }))
    }
  },
  async ({ observations, sourceRef }) => {
    const result = await store.addObservations(observations, sourceRef);
    // Alert callers when similar observations were detected
    let responseText = JSON.stringify(result, null, 2);
    const hasSimilar = result.some(r => r.similarExisting && r.similarExisting.length > 0);
    if (hasSimilar) {
      responseText = 'Note: Some observations are semantically similar to existing ones. Check similarExisting fields.\n\n' + responseText;
    }
    return {
      content: [{ type: "text" as const, text: responseText }],
      structuredContent: { results: result }
    };
  }
);

server.registerTool(
  "delete_entities",
  {
    title: "Delete Entities",
    description: "Delete multiple entities and their associated relations from the knowledge graph",
    inputSchema: { entityNames: z.array(z.string().min(1).max(500)).max(100).describe("An array of entity names to delete") },
    outputSchema: { success: z.boolean(), message: z.string() }
  },
  async ({ entityNames }) => {
    await store.deleteEntities(entityNames);
    return {
      content: [{ type: "text" as const, text: "Entities deleted successfully" }],
      structuredContent: { success: true, message: "Entities deleted successfully" }
    };
  }
);

server.registerTool(
  "delete_observations",
  {
    title: "Delete Observations",
    description: "Soft-delete observations: retires them (sets superseded_at) so they no longer appear in active queries, but keeps them recoverable via asOf / entity_timeline — it does NOT destroy data. Permanent removal is the automatic eviction sweep's job. Prefer supersede_observations when you have replacement content; use this to retire an observation without a replacement.",
    inputSchema: {
      deletions: z.array(z.object({
        entityName: z.string().min(1).max(500).describe("The name of the entity containing the observations"),
        contents: z.array(z.string().min(1).max(5000)).max(100).describe("An array of observation content strings to delete")
      })).max(100)
    },
    outputSchema: { success: z.boolean(), message: z.string() }
  },
  async ({ deletions }) => {
    await store.deleteObservations(deletions);
    return {
      content: [{ type: "text" as const, text: "Observations deleted successfully" }],
      structuredContent: { success: true, message: "Observations deleted successfully" }
    };
  }
);

server.registerTool(
  "delete_relations",
  {
    title: "Delete Relations",
    description: "Delete multiple relations from the knowledge graph",
    // Uses RelationBaseSchema (no .refine()) — delete is idempotent, so unnormalizable
    // names are treated as "no such relation" and silently skipped (#57).
    inputSchema: { relations: z.array(RelationBaseSchema).max(100).describe("An array of relations to delete") },
    outputSchema: { success: z.boolean(), message: z.string() }
  },
  async ({ relations }) => {
    await store.deleteRelations(relations);
    return {
      content: [{ type: "text" as const, text: "Relations deleted successfully" }],
      structuredContent: { success: true, message: "Relations deleted successfully" }
    };
  }
);

server.registerTool(
  "supersede_observations",
  {
    title: "Supersede Observations",
    description: "Atomically replace observations on entities. Retires the old observation and inserts the new one in a single transaction. Use this instead of delete+add when an observation's content has changed (e.g., updated status, count, or signature).",
    inputSchema: {
      supersessions: z.array(z.object({
        // EntityNameInputSchema rejects names that would collapse to empty (e.g. '---')
        // at the boundary, so the store layer never sees them.
        entityName: EntityNameInputSchema.describe("The entity whose observation to supersede"),
        oldContent: z.string().min(1).max(5000).describe("The exact text of the active observation to retire"),
        newContent: z.string().min(1).max(5000).describe("The replacement observation text"),
      })).max(100),
      sourceRef: SourceRefInputSchema,
    },
    outputSchema: { success: z.boolean(), message: z.string() }
  },
  async ({ supersessions, sourceRef }) => {
    await store.supersedeObservations(supersessions, sourceRef);
    return {
      content: [{ type: "text" as const, text: "Observations superseded successfully" }],
      structuredContent: { success: true, message: "Observations superseded successfully" }
    };
  }
);

server.registerTool(
  "read_graph",
  {
    title: "Read Graph",
    description: "Read the knowledge graph. Returns entities sorted by most recently updated, paginated. Use the returned nextCursor to fetch subsequent pages. Omit cursor for the first page. Relations: every relation TOUCHING a returned entity is included — the partner endpoint may not be on this page (it's a name; open_nodes it for content), a spanning relation appears on each endpoint's page (dedup on from+to+relationType when unioning), and the union across all pages is the COMPLETE active relation set. With projectId, cross-project relations are excluded (endpoints filtered against the whole project + global set, not the page).",
    inputSchema: {
      projectId: ProjectIdSchema,
      cursor: z.string().max(10000).optional().describe("Opaque cursor from a previous response for fetching the next page. Omit for first page."),
      limit: z.number().int().min(1).max(100).optional().default(40).describe("Max entities per page (default 40, max 100)"),
      asOf: z.string().datetime({ offset: false }).optional().describe("ISO 8601 UTC timestamp (Z suffix only — no offsets). Returns graph state as it was at this moment. Omit for current state. When paginating, you MUST re-pass the same asOf on every page request — the cursor fingerprint encodes the temporal context, and a mismatched (or missing) asOf on a follow-up page will be rejected with InvalidCursorError."),
    },
    outputSchema: PaginatedOutputSchema,
  },
  async ({ projectId, cursor, limit, asOf }) => {
    // limit is always a number (Zod default 40), so pagination is always active via MCP.
    // The store's "return all" path only triggers for direct programmatic callers.
    const result = await store.readGraph(normalizeProjectId(projectId), { cursor, limit }, asOf);
    return {
      content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
      structuredContent: { ...result }
    };
  }
);

server.registerTool(
  "search_nodes",
  {
    title: "Search Nodes",
    description: "Search for nodes in the knowledge graph. Default order is most-recently-updated, paginated (use the returned nextCursor for subsequent pages; omit cursor for the first page); an entity whose name is exactly the query comes first. Pass orderBy:'relevance' to get the BEST-MATCHING entities instead — a rank fusion of substring, full-text (BM25), and semantic-vector matches, top-k only (no cursor, no asOf). Prefer relevance when hunting for the right memory by topic; prefer recency (default) when scanning what changed lately or when paginating. Each entity shows at most three observations in full (matches first, or the newest when the query is only the entity's name), one-line hints for ten others (in the same order), and counts by memoryType for the rest; unshownMatches says how many matches are not in full. The whole result has a size budget, so a smaller limit shows more of each entity. To read an observation that is only hinted, search for the hint's opening words, going past the entity's own name, with limit 1 and check that the answer is the row you meant; a hint marked 'summary:' may not contain the row's own words, so search for its subject. For one that is only counted, search with more specific words. open_nodes reads everything about an entity, newest first, page by page. Relations: every relation TOUCHING a returned entity is included, unless relationsOmitted says some were trimmed (the partner may not be in this result — it's a name; open_nodes it for content). With projectId, cross-project relations are excluded (filtered against the whole project + global set).",
    inputSchema: {
      query: z.string().min(1).max(5000).describe("The search query to match against entity names, types, and observation content"),
      projectId: ProjectIdSchema,
      cursor: z.string().max(10000).optional().describe("Opaque cursor from a previous response for fetching the next page. Omit for first page. Not compatible with orderBy:'relevance'."),
      // 12, not 40 as in read_graph: at 40 the size budget is spread so thin that most
      // entities show no observation in full.
      limit: z.number().int().min(1).max(100).optional().default(12).describe("Max entities per page (default 12, max 100). A higher limit finds more entities but shows less of each."),
      asOf: z.string().datetime({ offset: false }).optional().describe("ISO 8601 UTC timestamp (Z suffix only — no offsets). Returns graph state as it was at this moment. Omit for current state. When paginating, you MUST re-pass the same asOf on every page request — the cursor fingerprint encodes the temporal context, and a mismatched (or missing) asOf on a follow-up page will be rejected with InvalidCursorError. Not compatible with orderBy:'relevance'."),
      memoryType: z.string().min(1).max(50).optional().describe("Return only entities where an observation of this memory_type (e.g., 'decision', 'procedure', 'preference') matches the query, or whose name or type matches it and that have such an observation. Omit to search all types."),
      orderBy: z.enum(['recency', 'relevance']).optional().describe("'recency' (default): updated_at DESC with cursor pagination, except that an entity whose name is exactly the query comes first. 'relevance': fused ranking (substring + BM25 + vector), returns the top `limit` results with nextCursor always null; rejects cursor and asOf."),
    },
    outputSchema: SearchOutputSchema,
  },
  async ({ query, projectId, cursor, limit, asOf, memoryType, orderBy }) => {
    // Cross-field validation (cursor/asOf vs orderBy:'relevance') happens in the
    // store's guard, not here: registerTool takes a per-field ZodRawShape, which
    // has no cross-field refinement hook. The store throws a caller-readable error.
    // `limit` bounds entities, not size, so how much of each entity to show is decided
    // here rather than in the store: the store's own callers still get every observation.
    let result: ShapedSearchResult;
    let size = limit;
    for (;;) {
      const semanticHits = new Map<string, number>();
      const found = await store.searchNodes(query, normalizeProjectId(projectId), { cursor, limit: size }, asOf, memoryType, orderBy, semanticHits);
      result = shapeSearchResult(found, query, memoryType, semanticHits);
      const length = JSON.stringify(result).length;
      if (length <= SEARCH_RESULT_CHAR_BUDGET || result.entities.length <= 1) break;
      // Only a page of very many entities with long names gets here: their names alone
      // are over the budget. A shorter page is asked for, rather than cut here, so that
      // the store builds a cursor that continues after the last entity returned.
      // The page shrinks every time, because length is greater than the budget.
      size = Math.max(1, Math.floor(result.entities.length * SEARCH_RESULT_CHAR_BUDGET / length));
    }
    // When memoryType is set but no results found, add a hint — a typo in
    // memoryType silently returns empty and is indistinguishable from "no
    // entities of this type." The hint lists known types so the caller can
    // spot the mismatch.
    // Not indented, unlike the other tools: indentation made this copy 14 to 20%
    // larger than the compact one, which is the one held to the budget.
    let text = JSON.stringify(result);
    if (memoryType && result.entities.length === 0 && !KNOWN_MEMORY_TYPES.includes(memoryType)) {
      text += `\n\nNote: no results for memoryType '${memoryType}'. Known types: ${KNOWN_MEMORY_TYPES.join(', ')}.`;
    }
    return {
      content: [{ type: "text" as const, text }],
      structuredContent: { ...result }
    };
  }
);

server.registerTool(
  "open_nodes",
  {
    title: "Open Nodes",
    description: "Open specific nodes in the knowledge graph by their names and read their observations in full, newest first. An answer holds about 36,000 characters: an entity with more shows the newest that fit, its observationCount, and a nextCursor. To read on, open that entity by itself with the cursor; without a nextCursor you have seen all of it. Observations written after your first page are not shown on later ones; pass the same asOf on every page for a fixed state. To find one fact in a large entity, search_nodes is quicker.",
    inputSchema: {
      names: z.array(z.string().min(1).max(500)).max(100).describe("An array of entity names to retrieve"),
      cursor: z.string().max(100).regex(OPEN_CURSOR_PATTERN, "Not a cursor that open_nodes returned").optional().describe("nextCursor of an entity from an earlier answer, to read its older observations. Only with that one name."),
      projectId: ProjectIdSchema,
      asOf: z.string().datetime({ offset: false }).optional().describe("ISO 8601 UTC timestamp (Z suffix only — no offsets). Returns entity state as it was at this moment. Omit for current state."),
    },
    outputSchema: {
      entities: z.array(EntityOutputSchema.extend({
        observations: z.array(ObservationSchema).describe("Observations in full, newest first: all of them, or as many as fit"),
        observationCount: z.number().optional().describe("How many active observations the entity has. Present only when this answer does not show all of them."),
        nextCursor: z.string().optional().describe("Pass it as cursor, with this one name, to read the older observations. Absent when none are left."),
      })),
      relations: z.array(RelationOutputSchema).describe("Relations of the opened entities, SUPERSEDES first. Answers to a cursor leave them out."),
      relationsOmitted: z.number().optional().describe("Present only when relations were left out: how many. get_connected_context with maxHops 1 lists those of a single entity (50 neighbours unless maxNodes says more)."),
    }
  },
  async ({ names, cursor, projectId, asOf }) => {
    if (cursor !== undefined && names.length !== 1) {
      throw new Error('cursor continues one entity: pass exactly one name with it');
    }
    const opened = shapeOpenedNodes(await store.openNodes(names, normalizeProjectId(projectId), asOf), cursor, SEARCH_RESULT_CHAR_BUDGET, asOf);
    return {
      content: [{ type: "text" as const, text: JSON.stringify(opened) }],
      structuredContent: { ...opened }
    };
  }
);

server.registerTool(
  "get_connected_context",
  {
    title: "Get Connected Context",
    description:
      "Walk the relation graph outward from an entity (up to maxHops) and return its structurally-connected neighborhood: lightweight nodes (name, type, hop distance, shortest path) plus the edges among them. Surfaces INDIRECT facts that search/recall miss because they aren't textually similar to your query — e.g. a sanction two hops from a loan applicant. Use it before deciding anything about an entity. Returns structure only (no observation content) — call open_nodes for the full content of a node that matters. Also reports any directed cycles among the returned edges, to catch circular logic mechanically. Complements find_precedents (similar facts) and open_nodes (direct neighbors only).",
    inputSchema: {
      seedEntity: z.string().min(1).max(500).describe("Entity to traverse from (any surface form)"),
      maxHops: z.number().int().min(1).max(6).optional().default(3)
        .describe("How many edges deep to walk (default 3, max 6). 2 reaches an indirect disqualifier; raise toward 6 to trace a long root-cause chain."),
      direction: z.enum(['out', 'in', 'both']).optional().default('both')
        .describe("Edge directions to follow: out (from->to), in (to->from), or both (default)."),
      maxNodes: z.number().int().min(1).max(200).optional().default(50)
        .describe("Cap on returned nodes; sets truncated=true if more were reachable."),
      relationTypes: z.array(z.string().min(1).max(500)).max(50).optional()
        .describe("Restrict the walk to these relation types (case-insensitive). Omit to follow all edges; pass e.g. ['CAUSED_BY'] to trace causal chains only."),
      projectId: ProjectIdSchema,
      asOf: z.string().datetime({ offset: false }).optional()
        .describe("ISO 8601 UTC timestamp (Z suffix only — no offsets). Walk the graph as it was at this moment. Omit for current state."),
    },
    outputSchema: {
      seed: z.string(),
      nodes: z.array(ConnectedNodeOutputSchema),
      relations: z.array(RelationOutputSchema),
      cycles: z.array(z.array(z.string())).describe("Directed cycles among the returned edges (each: nodes round the loop, entry repeated to close). Empty = acyclic. Use to catch circular logic."),
      truncated: z.boolean(),
    },
  },
  async ({ seedEntity, maxHops, direction, maxNodes, relationTypes, projectId, asOf }) => {
    const result = await store.getConnectedContext(seedEntity, { maxHops, direction, maxNodes, relationTypes, projectId: normalizeProjectId(projectId), asOf });
    return {
      content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
      structuredContent: { ...result }
    };
  }
);

server.registerTool(
  "find_precedents",
  {
    title: "Find Precedents",
    description:
      "Retrieve past observations RANKED by semantic similarity (cosine) to `query` — the most similar PRIOR decisions/situations to a current one. Unlike search_nodes (recency-ordered recall) and get_connected_context (structural neighbors), this ranks by MEANING and returns a score per result. Pass memoryType:'decision' for decision precedents. If vectorSearchEnabled is false the model/vectors are unavailable — fall back to search_nodes for recall.",
    inputSchema: {
      query: z.string().min(1).max(5000).describe("Situation/scenario text to find precedents for"),
      projectId: ProjectIdSchema,
      memoryType: z.string().min(1).max(50).optional().describe("Optional filter; recommend 'decision' for precedent recall. Omit for all types."),
      limit: z.number().int().min(1).max(50).optional().default(5).describe("Max precedents to return (default 5)"),
      minSimilarity: z.number().min(0).max(1).optional().default(PRECEDENT_FLOOR).describe(`Cosine floor (default ${PRECEDENT_FLOOR}); lower than dedup thresholds because precedents are related, not duplicates`),
      // The `rerank` param was REMOVED from the tool surface 2026-07-04 (Dustin-approved):
      // the DEF-RR-02 blind gate failed decisively (rerank-on won 3/18) and the NO-GO is
      // permanent under the current fusion weights. The store-level option and the
      // PageRank/fusion machinery remain (tested, available programmatically) for any
      // future re-weighted experiment — only the MCP boundary dropped it, so live
      // behavior is unchanged (the default was always false).
    },
    outputSchema: {
      precedents: z.array(PrecedentMatchOutputSchema),
      modelReady: z.boolean(),
      vectorSearchEnabled: z.boolean(),
    },
  },
  async ({ query, projectId, memoryType, limit, minSimilarity }) => {
    const result = await store.findPrecedents(query, normalizeProjectId(projectId), { memoryType, limit, minSimilarity });
    return {
      content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
      structuredContent: { ...result }
    };
  }
);

server.registerTool(
  "list_projects",
  {
    title: "List Projects",
    description: "List all project names in the knowledge graph",
    inputSchema: {},
    outputSchema: { projects: z.array(z.string()) }
  },
  async () => {
    // Returns all distinct non-null project names from the store
    const projects = await store.listProjects();
    return {
      content: [{ type: "text" as const, text: JSON.stringify(projects, null, 2) }],
      structuredContent: { projects }
    };
  }
);

server.registerTool(
  "invalidate_relations",
  {
    title: "Invalidate Relations",
    description: "Mark relations as no longer active by setting their superseded_at timestamp. " +
      "The relations are preserved for history but hidden from active queries (readGraph, searchNodes, openNodes). " +
      "Idempotent — already-invalidated relations are silently skipped. " +
      "Use this instead of delete_relations when you want to preserve the relation's history.",
    inputSchema: {
      relations: z.array(z.object({
        from: z.string().min(1).max(500).describe("Source entity name"),
        to: z.string().min(1).max(500).describe("Target entity name"),
        relationType: z.string().min(1).max(500).describe("The type of the relation"),
      })).min(1).max(100).describe("Relations to invalidate"),
    },
    outputSchema: {
      success: z.boolean(),
      message: z.string(),
      invalidated: z.number().describe("Number of relations actually invalidated"),
      requested: z.number().describe("Number of relations in the input"),
    }
  },
  async ({ relations }) => {
    const changed = await store.invalidateRelations(relations);
    // Report actual changes vs requested — already-invalidated relations are skipped
    const message = changed === relations.length
      ? `Invalidated ${changed} relation(s).`
      : `Invalidated ${changed} of ${relations.length} relation(s) (${relations.length - changed} already inactive).`;
    return {
      content: [{ type: "text" as const, text: message }],
      structuredContent: { success: true, message, invalidated: changed, requested: relations.length }
    };
  }
);

server.registerTool(
  "entity_timeline",
  {
    title: "Entity Timeline",
    description: "Returns full history of an entity including superseded observations and invalidated relations. " +
      "Unlike readGraph/searchNodes which only show active items, this shows the complete change history " +
      "with status indicators ('active', 'superseded', or 'tombstoned') on each observation and relation.",
    inputSchema: {
      entityName: z.string().min(1).max(500).describe("Name of the entity to get timeline for"),
      projectId: ProjectIdSchema,
    },
    outputSchema: {
      name: z.string(),
      entityType: z.string(),
      project: z.string().nullable(),
      createdAt: z.string(),
      updatedAt: z.string(),
      observations: z.array(z.object({
        content: z.string(),
        createdAt: z.string(),
        supersededAt: z.string(),
        sourceInstance: z.string(),
        status: z.enum(['active', 'superseded', 'tombstoned']),
        // Valid time (v14) — declared so it's in the advertised output contract
        // (the SDK does not strip undeclared keys; verified 2026-07-04).
        validFrom: z.string().optional(),
        validUntil: z.string().optional(),
        // Provenance (v18) — same advertised-contract rationale.
        sourceRef: z.string().optional(),
      })),
      relations: z.array(z.object({
        from: z.string(),
        to: z.string(),
        relationType: z.string(),
        createdAt: z.string(),
        supersededAt: z.string(),
        status: z.enum(['active', 'superseded', 'tombstoned']),
        // Valid time (v14) — an invalidated relation's valid window is only
        // naturally visible on the timeline; declared so SDK validation keeps it.
        validFrom: z.string().optional(),
        validUntil: z.string().optional(),
      })),
    }
  },
  async ({ entityName, projectId }) => {
    const result = await store.entityTimeline(entityName, normalizeProjectId(projectId));
    if (!result) {
      return {
        content: [{ type: "text" as const, text: `Entity "${entityName}" not found.` }],
        isError: true,
      };
    }
    return {
      content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
      structuredContent: result as unknown as Record<string, unknown>,
    };
  }
);

server.registerTool(
  "set_observation_metadata",
  {
    title: "Set Observation Metadata",
    description: "Updates importance, context layer, memory type, VALID TIME, and/or summary on existing observations " +
      "without superseding them. Preserves the observation's identity, timestamps, and embeddings. " +
      "Use this to promote observations to L0/L1, adjust importance, tag memory type, record when " +
      "a fact was true IN THE WORLD (validFrom/validUntil — distinct from when the database learned it), " +
      "or set a summary — the compact hint get_context_layers uses for this observation in the L1 index " +
      "when it doesn't fit the featured budget (default hint: first 100 chars of content). " +
      "Observations are identified by (entityName, content) exact match.",
    inputSchema: {
      updates: z.array(z.object({
        // EntityNameInputSchema (with .refine()) — write-path validation rejects names
        // that normalize to empty. The entity must exist; throwing on not-found is correct.
        entityName: EntityNameInputSchema.describe("The entity owning the observation"),
        content: z.string().min(1).max(5000).describe("Exact content of the observation to update"),
        importance: z.number().min(1).max(5).optional()
          .describe("Importance score 1.0-5.0. Only updated if provided."),
        contextLayer: z.enum(['L0', 'L1']).nullable().optional()
          .describe("'L0' = always loaded, 'L1' = session start, null = demote to on-demand (L2). Only updated if key present."),
        memoryType: z.string().min(1).max(50).nullable().optional()
          .describe("Memory type tag (e.g. 'decision','preference','fact','problem','procedure'). null = unclassified. Only updated if key present."),
        validFrom: z.string().datetime({ offset: false }).nullable().optional()
          .describe("VALID-TIME start: when the fact became true in the world (ISO 8601 UTC, Z suffix). null clears. Only updated if key present."),
        validUntil: z.string().datetime({ offset: false }).nullable().optional()
          .describe("VALID-TIME end: when the fact stopped being true in the world (ISO 8601 UTC, Z suffix). null clears. Only updated if key present."),
        summary: z.string().min(1).max(200).nullable().optional()
          .describe("L1-index hint override (≤200 chars) — shown for this observation when it overflows get_context_layers' featured tier. null clears back to the first-100-chars auto-fallback. Only updated if key present."),
      }).refine(
        // At least one metadata field must be provided — otherwise the update is a no-op
        // and the caller gets a misleading "0 not found" response.
        (obj) => obj.importance !== undefined || 'contextLayer' in obj || 'memoryType' in obj || 'validFrom' in obj || 'validUntil' in obj || 'summary' in obj,
        { message: "At least one of importance, contextLayer, memoryType, validFrom, validUntil, or summary must be provided" }
      )).min(1).max(100).describe("Observations to update"),
    },
    outputSchema: {
      updated: z.number().describe("Number of observations actually updated"),
    }
  },
  async ({ updates }) => {
    try {
      const count = await store.setObservationMetadata(updates);
      const message = count === updates.length
        ? `Updated metadata on ${count} observation(s).`
        : `Updated ${count} of ${updates.length} observation(s) (${updates.length - count} not found).`;
      return {
        content: [{ type: "text" as const, text: message }],
        structuredContent: { updated: count },
      };
    } catch (error: unknown) {
      // Consistent with entity_timeline's not-found handling — return isError
      // instead of letting the throw propagate to the MCP SDK's generic handler.
      const msg = error instanceof Error ? error.message : String(error);
      return {
        content: [{ type: "text" as const, text: msg }],
        isError: true,
      };
    }
  }
);

server.registerTool(
  "get_context_layers",
  {
    title: "Get Context Layers",
    description: "Returns L0 and L1 observations — the 'push' layers that should be restored at session " +
      "start or after compaction. L0 (~100 token guideline, unbudgeted) holds core identity and rules. " +
      "L1 is TWO-TIER: the featured tier (~3000 token budget) carries full text sorted by importance; " +
      "everything L1 that doesn't fit appears in L1Index (~1000 token budget) as per-entity breadcrumbs " +
      "(entity, type, count, hint) — open_nodes an entity to pull its full content. L1Index is ABSENT " +
      "when all L1 content fit (L1 is complete). Call this from SessionStart and PostCompact hooks to " +
      "automatically restore critical context.",
    inputSchema: {
      projectId: ProjectIdSchema,
      layers: z.array(z.enum(['L0', 'L1'])).optional()
        .describe("Which layers to return. Defaults to ['L0', 'L1']. Pass ['L0'] for identity-only."),
    },
    outputSchema: {
      L0: z.array(z.object({
        entityName: z.string(),
        content: z.string(),
        importance: z.number(),
        memoryType: z.string().nullable(),
        sourceInstance: z.string(),
      })).describe("Core identity and rules (always loaded)"),
      L1: z.array(z.object({
        entityName: z.string(),
        content: z.string(),
        importance: z.number(),
        memoryType: z.string().nullable(),
        sourceInstance: z.string(),
        updatedAt: z.string().optional(),
      })).describe("Session-start context, featured tier (full text, most important first)"),
      // The v16 index tier — declared so L1Index is in the tools/list-advertised
      // contract (the #86/#87 lesson was undeclared output fields going unnoticed;
      // note the SDK does NOT strip undeclared keys — verified 2026-07-04, see
      // mcp-server-harness.test.ts's header and its case (a) declaration guard).
      L1Index: z.array(z.object({
        entityName: z.string(),
        entityType: z.string(),
        observationCount: z.number().describe("L1 observations on this entity that were NOT featured"),
        hint: z.string().describe("Compact per-entity hint (summaries or first-100-chars, ≤200 chars)"),
      })).optional().describe("Breadcrumbs for L1 content that overflowed the featured budget. ABSENT when L1 is complete."),
      tokenEstimate: z.number().describe("Approximate token count (chars / 4), featured + index"),
    }
  },
  async ({ projectId, layers }) => {
    const normalizedProject = normalizeProjectId(projectId);
    const result = await store.getContextLayers(normalizedProject, layers);

    // Build a human-readable summary for the text content.
    const l0Count = result.L0.length;
    const l1Count = result.L1.length;
    const parts = [];
    if (l0Count > 0) parts.push(`${l0Count} L0 observation(s)`);
    if (l1Count > 0) parts.push(`${l1Count} L1 observation(s)`);
    if (result.L1Index) parts.push(`${result.L1Index.length} L1-index entr(ies) for unfeatured content`);
    const summary = parts.length > 0
      ? `Context layers: ${parts.join(', ')} (~${result.tokenEstimate} tokens)`
      : 'No L0 or L1 observations found.';

    return {
      content: [{ type: "text" as const, text: summary }],
      structuredContent: result as unknown as Record<string, unknown>,
    };
  }
);

server.registerTool(
  "get_summary",
  {
    title: "Get Summary",
    description: "Returns a concise knowledge graph snapshot for session-start briefings: " +
      "top observations ranked by importance (then recency), recently updated entities with " +
      "observation counts, and aggregate stats (graph-wide totals for entities, observations, relations, projects — " +
      "stats are NOT scoped by projectId even when provided). " +
      "Use excludeContextLayers to avoid double-counting observations already loaded by get_context_layers.",
    inputSchema: {
      projectId: ProjectIdSchema,
      excludeContextLayers: z.boolean().optional()
        .describe("When true, excludes L0/L1 observations from topObservations (to deduplicate with get_context_layers). Default false."),
      limit: z.number().int().min(1).max(100).optional()
        .describe("Max number of top observations to return. Default 20."),
      memoryType: z.string().min(1).max(50).optional()
        .describe("Filter topObservations and recentEntities to those with this memory_type (e.g., 'decision', 'procedure'). Stats remain unfiltered. Omit for all types."),
    },
    outputSchema: {
      topObservations: z.array(z.object({
        entityName: z.string(),
        content: z.string(),
        importance: z.number(),
        memoryType: z.string().nullable(),
        sourceInstance: z.string(),
        updatedAt: z.string(),
      })).describe("Highest-importance observations, sorted by importance DESC then recency DESC"),
      recentEntities: z.array(z.object({
        name: z.string(),
        entityType: z.string(),
        observationCount: z.number(),
        updatedAt: z.string(),
      })).describe("5 most recently updated entities with their observation counts"),
      stats: z.object({
        totalEntities: z.number(),
        totalObservations: z.number(),
        totalRelations: z.number(),
        projectCount: z.number(),
      }).describe("Aggregate counts across the knowledge graph"),
    }
  },
  async ({ projectId, excludeContextLayers, limit, memoryType }) => {
    const normalizedProject = normalizeProjectId(projectId);
    const result = await store.getSummary(normalizedProject, excludeContextLayers, limit, memoryType);

    // Build a human-readable summary for the text content.
    const obsCount = result.topObservations.length;
    const entCount = result.recentEntities.length;
    const { totalEntities, totalObservations, totalRelations, projectCount } = result.stats;
    let text = `Summary: ${obsCount} top observation(s), ${entCount} recent entit${entCount === 1 ? 'y' : 'ies'}. ` +
      `Graph totals: ${totalEntities} entities, ${totalObservations} observations, ` +
      `${totalRelations} relations across ${projectCount} project(s).`;

    // Hint when memoryType is set but no results found — a typo silently
    // returns empty, which is indistinguishable from "no entities of this type."
    if (memoryType && obsCount === 0 && entCount === 0 && !KNOWN_MEMORY_TYPES.includes(memoryType)) {
      text += `\n\nNote: no results for memoryType '${memoryType}'. Known types: ${KNOWN_MEMORY_TYPES.join(', ')}.`;
    }

    return {
      content: [{ type: "text" as const, text }],
      structuredContent: result as unknown as Record<string, unknown>,
    };
  }
);

server.registerTool(
  "check_duplicates",
  {
    title: "Check Duplicates",
    description: "Pre-write duplicate check. Embeds candidate observations and queries for " +
      `semantically similar existing observations (cosine > ${DUPLICATE_THRESHOLD}) on the same entity. ` +
      "Does NOT write anything — use before add_observations to avoid redundancy. " +
      "Returns modelReady: false if embeddings are unavailable (vector search off or model not loaded).",
    inputSchema: {
      candidates: z.array(z.object({
        entityName: z.string().min(1).max(500).describe("Name of the entity to check against"),
        content: z.string().min(1).max(5000).describe("Candidate observation content to check for duplicates"),
      })).min(1).max(50).describe("Array of candidate observations to check (max 50)"),
    },
    outputSchema: {
      results: z.array(z.object({
        entityName: z.string(),
        candidateContent: z.string(),
        matches: z.array(z.object({
          content: z.string(),
          similarity: z.number(),
          createdAt: z.string(),
        })),
      })),
      modelReady: z.boolean(),
    },
  },
  async ({ candidates }) => {
    // Entity name normalization happens inside the store layer (sqlite-store.ts
    // calls normalizeEntityName() during the lookup). The Zod schema refinement
    // above validates that names CAN be normalized; the store resolves them.
    const result = await store.checkDuplicates(candidates);
    return {
      content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
      structuredContent: result as unknown as Record<string, unknown>,
    };
  }
);

// --- Prospective memory tools (v1.7.0) ---
// Output shape for a stored trigger. firedAt '' = pending, ISO = fired (one-shot).
const ProspectiveTriggerOutputSchema = z.object({
  id: z.number(),
  triggerText: z.string(),
  payload: z.string(),
  project: z.string().nullable(),
  createdAt: z.string(),
  firedAt: z.string().describe("'' = pending, ISO 8601 UTC = fired (one-shot)"),
});
// A fired trigger additionally carries its cosine similarity to the checked context.
const FiredTriggerOutputSchema = ProspectiveTriggerOutputSchema.extend({
  similarity: z.number().describe("Cosine similarity of the trigger condition to the checked context (rounded, 3dp)"),
});

server.registerTool(
  "set_prospective_trigger",
  {
    title: "Set Prospective Trigger",
    description: "Store a \"when situation X arises, remember Y\" trigger — the one CONDITION-FIRED recall path (every other memory surface is retrospective search-on-demand). triggerText is the condition matched SEMANTICALLY against future context; payload is what to surface when it fires. One-shot: firing retires the trigger. Pair with check_prospective_triggers at session start / on project switch. Requires vector search (the match is semantic).",
    inputSchema: {
      triggerText: z.string().min(1).max(1000).describe("The CONDITION to watch for, phrased as the situation it should match (e.g. 'when the user next works on the astro gallery deploy')"),
      payload: z.string().min(1).max(5000).describe("What to surface when the condition fires (the reminder/instruction/context)"),
      projectId: ProjectIdSchema,
    },
    outputSchema: { trigger: ProspectiveTriggerOutputSchema },
  },
  async ({ triggerText, payload, projectId }) => {
    const trigger = await store.setProspectiveTrigger(triggerText, payload, normalizeProjectId(projectId));
    return {
      content: [{ type: "text" as const, text: JSON.stringify(trigger, null, 2) }],
      structuredContent: { trigger },
    };
  }
);

server.registerTool(
  "check_prospective_triggers",
  {
    title: "Check Prospective Triggers",
    description: `Fire any prospective triggers whose condition semantically matches the current context. Embeds contextText once and fires every PENDING in-scope trigger with cosine >= threshold (default ${TRIGGER_THRESHOLD}), returning each with its payload and score; firing is one-shot (a fired trigger won't fire again). CALL THIS at session start and on project switch, passing the current project + a one-line description of what you're about to do as contextText. If vectorSearchEnabled is false the model/vectors are unavailable and nothing was checked (no substring fallback).`,
    inputSchema: {
      contextText: z.string().min(1).max(5000).describe("The current situation to match triggers against (e.g. a one-line description of the task at hand)"),
      projectId: ProjectIdSchema,
      threshold: z.number().min(0).max(1).optional().describe(`Cosine floor to fire (default ${TRIGGER_THRESHOLD}). Higher = stricter matching.`),
    },
    outputSchema: {
      fired: z.array(FiredTriggerOutputSchema),
      vectorSearchEnabled: z.boolean().describe("false = model/vectors unavailable; nothing was checked (empty fired does NOT mean 'no matches')"),
    },
  },
  async ({ contextText, projectId, threshold }) => {
    const result = await store.checkProspectiveTriggers(contextText, normalizeProjectId(projectId), threshold);
    return {
      content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
      structuredContent: { ...result },
    };
  }
);

server.registerTool(
  "list_prospective_triggers",
  {
    title: "List Prospective Triggers",
    description: "List prospective triggers for management. Pending only by default; set includeFired to see fired ones too. Scoped to the given project + global when projectId is set.",
    inputSchema: {
      projectId: ProjectIdSchema,
      includeFired: z.boolean().optional().default(false).describe("Include already-fired triggers (default false — pending only)"),
    },
    outputSchema: { triggers: z.array(ProspectiveTriggerOutputSchema) },
  },
  async ({ projectId, includeFired }) => {
    const triggers = await store.listProspectiveTriggers(normalizeProjectId(projectId), includeFired);
    return {
      content: [{ type: "text" as const, text: JSON.stringify(triggers, null, 2) }],
      structuredContent: { triggers },
    };
  }
);

server.registerTool(
  "delete_prospective_triggers",
  {
    title: "Delete Prospective Triggers",
    description: "HARD-delete prospective triggers by id (removes them and their vectors permanently). This is a DELIBERATE exception to the preservation lifecycle used everywhere else in this server (delete_observations soft-retires; eviction tombstones): a trigger is ephemeral INTENT, not knowledge, so there is no history worth keeping. Idempotent — unknown ids are silently ignored.",
    inputSchema: {
      ids: z.array(z.number().int()).min(1).max(100).describe("Trigger ids to delete"),
    },
    outputSchema: { deleted: z.number().describe("Number of triggers actually deleted"), requested: z.number() },
  },
  async ({ ids }) => {
    const deleted = await store.deleteProspectiveTriggers(ids);
    const message = `Deleted ${deleted} of ${ids.length} trigger(s).`;
    return {
      content: [{ type: "text" as const, text: message }],
      structuredContent: { deleted, requested: ids.length },
    };
  }
);

/**
 * Entry point. Resolves the storage configuration, instantiates the appropriate store,
 * and starts the MCP server on stdio transport.
 */
async function main() {
  const config = await ensureMemoryFilePath();

  // SQLite is the only backend since v1.6.0; ensureMemoryFilePath already resolved
  // (and, for a legacy .jsonl path, redirected) the path to a .db file.
  store = new SqliteStore(config.path);
  await store.init();

  const transport = new StdioServerTransport();
  await server.connect(transport);
  console.error("Knowledge Graph MCP Server running on stdio");
}

// Guard the entry-point call so tests can `import` this module for the
// wireForTesting() seam without booting stdio + opening the default DB.
// MEMORY_SKIP_MAIN=1 (set by the in-process harness before import) skips main;
// unset -- the production case -- runs main exactly as before (byte-identical).
if (process.env.MEMORY_SKIP_MAIN !== '1') {
  main().catch((error) => {
    console.error("Fatal error in main():", error);
    process.exit(1);
  });
}

// Graceful shutdown: signal the embedding sweep to stop, then close the database
// to release SQLite file locks and flush WAL. Without this, -wal and -shm sidecar
// files may linger on disk after unclean exit. Wrapped in try/catch so
// process.exit() always runs even if close() throws.
process.on('SIGINT', async () => {
  try {
    if (store) {
      store.shutdown();
      await store.close();
    }
  } catch (err) {
    console.error('Error closing store during SIGINT shutdown:', err);
  }
  process.exit(0);
});
process.on('SIGTERM', async () => {
  try {
    if (store) {
      store.shutdown();
      await store.close();
    }
  } catch (err) {
    console.error('Error closing store during SIGTERM shutdown:', err);
  }
  process.exit(0);
});
