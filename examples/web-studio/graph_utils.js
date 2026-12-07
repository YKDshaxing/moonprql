// Pure graph extraction helpers shared by `app.js` and automated regression tests.

/**
 * Extract relational nodes (`TableDecl`s + `Main Query`) and directed reference edges
 * (`TableRef.source -> container`, including `from`, `join.with`, `set_op.bottom`,
 * and `loop.initial` / `loop.self_ref` back-edges) from MoonPRQL's `rq_ir` JSON.
 */
export function extractRqGraph(rqIr) {
  const nodes = [];
  const edges = [];

  for (const tbl of rqIr.tables || []) {
    const idKey = `t:${tbl.id}`;
    const relKind = tbl.relation ? tbl.relation.kind : "unknown";
    let subtitle = relKind;
    if (relKind === "extern_ref" && Array.isArray(tbl.relation.path)) {
      subtitle = `extern: ${tbl.relation.path.join(".")}`;
    } else if (relKind === "literal" && Array.isArray(tbl.relation.rows)) {
      subtitle = `inline literal (${tbl.relation.rows.length} row)`;
    } else if (relKind === "loop") {
      subtitle = "recursive loop";
    } else if (relKind === "pipeline" && Array.isArray(tbl.relation.transforms)) {
      subtitle = `pipeline (${tbl.relation.transforms.length} ops)`;
    }
    nodes.push({
      key: idKey,
      id: tbl.id,
      title: tbl.name ? `T${tbl.id}: ${tbl.name}` : `T${tbl.id}`,
      subtitle,
      preferCte: Boolean(tbl.prefer_cte),
      kind: relKind,
      isMain: false,
    });
  }

  const mainKind = rqIr.relation ? rqIr.relation.kind : "unknown";
  const mainOps =
    rqIr.relation && Array.isArray(rqIr.relation.transforms)
      ? rqIr.relation.transforms.map((t) => t.kind)
      : [];
  nodes.push({
    key: "main",
    id: -1,
    title: "Main Query",
    subtitle: mainOps.length > 0 ? mainOps.join(" → ") : mainKind,
    preferCte: false,
    kind: mainKind,
    isMain: true,
  });

  function collectTransformEdges(transforms, targetKey) {
    for (const tr of transforms || []) {
      if (tr.kind === "from" && tr.table && typeof tr.table.source === "number") {
        edges.push({
          from: `t:${tr.table.source}`,
          to: targetKey,
          label: tr.table.name ? `from (${tr.table.name})` : "from",
          isLoopBack: false,
        });
      } else if (tr.kind === "join" && tr.with && typeof tr.with.source === "number") {
        const alias = tr.with.name ? ` (${tr.with.name})` : "";
        edges.push({
          from: `t:${tr.with.source}`,
          to: targetKey,
          label: `join:${tr.side || "inner"}${alias}`,
          isLoopBack: false,
        });
      } else if (tr.kind === "set_op" && tr.bottom && typeof tr.bottom.source === "number") {
        const alias = tr.bottom.name ? ` (${tr.bottom.name})` : "";
        edges.push({
          from: `t:${tr.bottom.source}`,
          to: targetKey,
          label: `set_op:${tr.op || "op"}${alias}`,
          isLoopBack: false,
        });
      }
    }
  }

  for (const tbl of rqIr.tables || []) {
    const targetKey = `t:${tbl.id}`;
    const rel = tbl.relation;
    if (!rel) {
      continue;
    }
    if (rel.kind === "pipeline") {
      collectTransformEdges(rel.transforms, targetKey);
    } else if (rel.kind === "loop") {
      if (rel.initial && typeof rel.initial.source === "number") {
        edges.push({
          from: `t:${rel.initial.source}`,
          to: targetKey,
          label: "loop init",
          isLoopBack: false,
        });
      }
      if (rel.self_ref && typeof rel.self_ref.source === "number") {
        edges.push({
          from: `t:${rel.self_ref.source}`,
          to: targetKey,
          label: "loop self_ref",
          isLoopBack: rel.self_ref.source === tbl.id,
        });
      }
      for (const tr of rel.step || []) {
        if (tr.kind === "from" && tr.table && tr.table.source === tbl.id) {
          continue;
        }
        collectTransformEdges([tr], targetKey);
      }
    }
  }

  if (rqIr.relation && rqIr.relation.kind === "pipeline") {
    collectTransformEdges(rqIr.relation.transforms, "main");
  } else if (rqIr.relation && rqIr.relation.kind === "loop") {
    if (rqIr.relation.initial && typeof rqIr.relation.initial.source === "number") {
      edges.push({
        from: `t:${rqIr.relation.initial.source}`,
        to: "main",
        label: "loop init",
        isLoopBack: false,
      });
    }
    edges.push({
      from: "main",
      to: "main",
      label: "loop self_ref",
      isLoopBack: true,
    });
  }

  return { nodes, edges };
}

/**
 * Traverse upstream `edges` (`from_node -> to_node`) starting from `selectedNodeId`,
 * returning `{ nodeById, subNodes, subEdges }` safely even when recursive `loop`
 * cycles exist.
 */
export function buildLineageSubgraph(lineage, selectedNodeId) {
  const nodeById = new Map();
  for (const n of lineage.nodes || []) {
    nodeById.set(n.id, n);
  }

  const outEdgesByFrom = new Map();
  for (const e of lineage.edges || []) {
    if (!outEdgesByFrom.has(e.from_node)) {
      outEdgesByFrom.set(e.from_node, []);
    }
    outEdgesByFrom.get(e.from_node).push(e);
  }

  const visitedNodes = new Set();
  const subEdges = [];
  const seenEdgeKeys = new Set();
  const queue = [selectedNodeId];
  visitedNodes.add(selectedNodeId);

  while (queue.length > 0) {
    const cur = queue.shift();
    for (const e of outEdgesByFrom.get(cur) || []) {
      const eKey = `${e.from_node}->${e.to_node}:${e.role}:${e.via_table_ref_id ?? ""}:${(e.transforms || []).join(",")}`;
      if (!seenEdgeKeys.has(eKey)) {
        seenEdgeKeys.add(eKey);
        subEdges.push(e);
      }
      if (!visitedNodes.has(e.to_node)) {
        visitedNodes.add(e.to_node);
        queue.push(e.to_node);
      }
    }
  }

  const subNodes = Array.from(visitedNodes)
    .map((id) => nodeById.get(id))
    .filter(Boolean);

  return { nodeById, subNodes, subEdges };
}
