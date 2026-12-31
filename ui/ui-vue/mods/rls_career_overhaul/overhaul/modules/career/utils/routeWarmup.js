// RLS Career Overhaul · https://github.com/RLS-Modding/rls_career_overhaul ; additional permission: licenses/RLS-BeamNG-Permission.txt
// Copyright (C) 2026 TheDarkDaemon
// SPDX-License-Identifier: AGPL-3.0-only

// Background route warmup: the runtime compiles each screen on first navigation, which makes
// the first open of heavy screens slow. Warm the screen graphs during browser idle time so
// navigation just instantiates already compiled modules.
import coreSnapshot from "./builtinCoreUi"
import { getFeatureRoutes, onFeatureRoutesChanged } from "./uiRouteCatalog"

const STEP_COOLDOWN_MS = 120
const START_DELAY_MS = 600

const queue = []
const enqueued = new Set()
let running = false
let started = false
let stopped = false
let timer = null
let timerIsIdle = false
let stopCatalogListener = null

function priorityFor(path, fallback) {
  if (path.endsWith("/BusinessComputerMain.vue")) return 0
  if (path.endsWith("/PartInventoryMain.vue")) return 1
  if (path.includes("/views/phone/")) return 2
  return fallback
}

function enqueue(path, priority) {
  if (typeof path !== "string" || !path || enqueued.has(path)) return
  enqueued.add(path)
  const item = { path, priority: priorityFor(path, priority) }
  let index = queue.findIndex(existing => existing.priority > item.priority)
  if (index === -1) index = queue.length
  queue.splice(index, 0, item)
}

function enqueueCoreRoutes() {
  const walk = (route, priority) => {
    if (!route) return
    if (route.component) enqueue(route.component, priority)
    for (const child of route.children || []) walk(child, priority + 1)
  }
  for (const root of coreSnapshot.roots || []) walk(root, 4)
}

function enqueueFeatureRoutes() {
  for (const entry of getFeatureRoutes()) {
    if (entry && entry.component) enqueue(entry.component, entry.ownerKind === "phone" ? 2 : 3)
  }
}

function clearTimer() {
  if (timer == null) return
  if (timerIsIdle) window.cancelIdleCallback(timer)
  else clearTimeout(timer)
  timer = null
}

function idleYield() {
  return new Promise(resolve => {
    if (typeof window.requestIdleCallback === "function") {
      window.requestIdleCallback(() => resolve(), { timeout: 200 })
    } else {
      setTimeout(resolve, 16)
    }
  })
}

function precompile(runtime, path) {
  if (typeof runtime.preload === "function") return runtime.preload(path)
  return runtime.precompile(path, idleYield)
}

function scheduleIdle(delay) {
  clearTimer()
  timer = setTimeout(() => {
    timer = null
    if (stopped) return
    if (typeof window.requestIdleCallback === "function") {
      timerIsIdle = true
      timer = window.requestIdleCallback(() => {
        timer = null
        timerIsIdle = false
        pump()
      }, { timeout: 1000 })
    } else {
      pump()
    }
  }, delay)
}

function pump() {
  if (stopped || running) return
  const runtime = window.__bngRuntime
  if (!runtime || (typeof runtime.preload !== "function" && typeof runtime.precompile !== "function")) return
  const next = queue.shift()
  if (!next) return
  running = true
  let pending
  try {
    // Compile the screen graph into the runtime cache; it does not execute components.
    pending = precompile(runtime, next.path)
  } catch (_) {
    pending = null
  }
  Promise.resolve(pending).catch(() => {}).finally(() => {
    running = false
    if (stopped) return
    scheduleIdle(STEP_COOLDOWN_MS)
  })
}

export function startRouteWarmup() {
  if (started && !stopped) return
  started = true
  stopped = false
  enqueueCoreRoutes()
  enqueueFeatureRoutes()
  if (!stopCatalogListener) {
    stopCatalogListener = onFeatureRoutesChanged(() => {
      if (stopped) return
      enqueueFeatureRoutes()
      // A new route can arrive while the queue is empty and no pump is pending.
      if (!running && timer == null) scheduleIdle(STEP_COOLDOWN_MS)
    })
  }
  scheduleIdle(START_DELAY_MS)
}

export function stopRouteWarmup() {
  stopped = true
  running = false
  queue.length = 0
  enqueued.clear()
  clearTimer()
  if (stopCatalogListener) {
    stopCatalogListener()
    stopCatalogListener = null
  }
}
