import path from "node:path";

export function siteTarget(root, base, link) {
  const target = link.startsWith("/") ? path.resolve(root, "." + link) : path.resolve(base, link);
  const rel = path.relative(root, target);
  if (rel === ".." || rel.startsWith(".." + path.sep) || path.isAbsolute(rel) || link.includes("\\")) {
    throw new Error("Link escapes site root");
  }
  return target;
}
