import {closeAnimated} from "./disclosure_motion.js"
import {sameTabClick} from "./workbench_navigation"

const PROJECT_WINDOW_MODES = new Set(["create", "open", "select"])
const CLOSE_SETTINGS = "genesis:close-settings-window"

export const windowMethods = {
  mountWindows() {
    this.settingsWindow = this.el.querySelector("#workbench-settings-window")
    this.settingsFrame = this.el.querySelector("#workbench-settings-frame")
    this.onWindowMessage = event => {
      if (event.origin === location.origin && this.settingsFrame &&
          event.source === this.settingsFrame.contentWindow && event.data === CLOSE_SETTINGS) {
        this.closeWindow(this.settingsWindow)
      }
    }
    this.onSettingsClose = () => {
      this.settingsFrame?.removeAttribute("src")
      // A remote settings save may not reach this page's config subscription.
      // Only a routed task-draft owner can reload the draft's model selection.
      const page = this.pageRoot()
      if (page?.querySelector("#dashboard-root[data-task-draft-scope]")) {
        this.pushEventTo(page, "retry_model_selection", {})
      }
    }
    this.settingsWindow?.addEventListener("close", this.onSettingsClose)
    window.addEventListener("message", this.onWindowMessage)
    this.handleEvent("workbench_project_window_close", () => {
      this.closeWindow(this.pageRoot()?.querySelector("#workbench-project-window"))
    })
  },

  destroyWindows() {
    this.settingsWindow?.removeEventListener("close", this.onSettingsClose)
    window.removeEventListener("message", this.onWindowMessage)
  },

  openPaletteWindow(event) {
    if (event.key !== "Enter" || !event.target.closest(".project-palette-overlay")) return false
    const action = this.pageRoot()?.querySelector(".project-palette-item[data-selected='true'][data-workbench-project-window]")
    return this.handleProjectWindow(event, action)
  },

  handleProjectWindow(event, trigger) {
    if (!PROJECT_WINDOW_MODES.has(trigger?.dataset.workbenchProjectWindow)) return false
    event.preventDefault()
    event.stopPropagation()
    this.openProjectWindow(trigger)
    return true
  },

  openProjectWindow(trigger) {
    const mode = trigger.dataset.workbenchProjectWindow
    const page = this.pageRoot()
    const component = page?.querySelector("#workbench-project-window-component")
    const dialog = component?.querySelector("#workbench-project-window")
    if (!PROJECT_WINDOW_MODES.has(mode) || !dialog) return
    const href = location.href
    this.pushEventTo(component, "prepare", {mode}, () => {
      // A prepare reply can arrive after navigation replaced the route or window.
      if (!this.el.isConnected || !dialog.isConnected || dialog.open || this.pageRoot() !== page ||
          location.href !== href || component.querySelector("#workbench-project-window") !== dialog) return
      if (trigger.closest("#project-omnibox")) this.pushEventTo(page, "close_project_palette", {})
      if (mode === "select") {
        page.querySelector("#workspace-toggle")?.focus({preventScroll: true})
        this.pushEventTo(page, "workspace_close", {})
      }
      dialog.showModal()
    })
  },

  openSettingsWindow(event, trigger) {
    const href = trigger.dataset.workbenchSettings
    if (!href || !trigger.matches("button[data-workbench-settings]") || !sameTabClick(event, trigger) ||
        !this.settingsWindow?.isConnected || this.settingsWindow.open || !this.settingsFrame?.isConnected) return
    event.preventDefault()
    this.settingsFrame.src = href
    this.settingsWindow.showModal()
  },

  closeWindow(dialog) {
    if (!dialog?.open) return
    closeAnimated(dialog, {panel: dialog, attr: "data-window-state"})
  },
}

export function forwardSettingsEscape() {
  if (window.parent !== window) window.parent.postMessage(CLOSE_SETTINGS, location.origin)
}
