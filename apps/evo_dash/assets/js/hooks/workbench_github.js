// WorkbenchGitHub hook: forwards the Source-Control footer Issues button's
// click to the ONE LiveComponent that owns the GitHub issues dialog.
//
// The footer button (`button.workbench-row.workbench-git-github-issues`) lives
// inside the `#workbench-git` LiveComponent, so its own `phx-click` would be
// sent to THAT component, while `open_github_issues` is handled by the
// ProjectsLive that hosts `dialog#github-issues-modal` (inside
// `#workbench-github-owner`). A hook `pushEventTo(target, event, payload)`
// routes the event to the component owning `target` instead, so the button
// carries `data-github-push-target="#workbench-github-owner"` and NO
// `phx-click`.
//
// The listener lives on the hook element itself (`this.el`), is bound exactly
// once (idempotent across `mounted()`/`updated()`), re-bound by `reconnected()`
// only when it was torn down, and removed in `destroyed()`. No timers, no
// `preventDefault()`: with no `phx-click` there is nothing to prevent, and a
// missing/blank/unresolvable target simply does nothing.

// --- WorkbenchGitHub: pure push-target resolution ---------------------------
// `dataset` is any plain object shaped like `element.dataset`; the documented
// key is the camelCase `githubPushTarget` (what `data-github-push-target`
// becomes), with the snake_case spelling accepted defensively for a
// hand-built object. Anything that is not a string, or trims to "", resolves
// to `null` — never a selector the hook could push to by accident.
function githubPushTarget(dataset) {
  if (!dataset || typeof dataset !== "object") return null;
  const raw = dataset.githubPushTarget !== undefined
    ? dataset.githubPushTarget
    : dataset.github_push_target;
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  return trimmed === "" ? null : trimmed;
}

// The click decision: push only when a target resolved AND that selector
// matches something in the document passed in as `doc` (the caller supplies
// `this.el.ownerDocument`, so the function itself touches no globals). A
// malformed selector is not a reason to throw out of a click handler.
function shouldPush({target, doc} = {}) {
  const selector = typeof target === "string" ? target.trim() : "";
  if (selector === "") return false;
  if (!doc || typeof doc.querySelector !== "function") return false;
  try {
    return Boolean(doc.querySelector(selector));
  } catch {
    return false;
  }
}
// WorkbenchGitHub hook:

const WorkbenchGitHub = {
  mounted() {
    this._onClick = () => {
      const target = githubPushTarget(this.el.dataset);
      if (!shouldPush({target, doc: this.el.ownerDocument})) return;
      this.pushEventTo(target, "open_github_issues", {});
    };
    this._bindClick();
  },

  updated() {
    // Morphdom patches replace `data-*` attributes but not this listener, and
    // the binding is guarded, so an update can never double-fire the push.
    this._bindClick();
  },

  reconnected() {
    // The element was detached and re-attached; `destroyed()` may have cleared
    // the binding in between, so re-bind only when it is actually missing.
    this._bindClick();
  },

  destroyed() {
    this._unbindClick();
  },

  _bindClick() {
    if (this._boundClick) return;
    this.el.addEventListener("click", this._onClick);
    this._boundClick = true;
  },

  _unbindClick() {
    if (!this._boundClick) return;
    this.el.removeEventListener("click", this._onClick);
    this._boundClick = false;
  },
};

export default WorkbenchGitHub;
export {githubPushTarget, shouldPush};
