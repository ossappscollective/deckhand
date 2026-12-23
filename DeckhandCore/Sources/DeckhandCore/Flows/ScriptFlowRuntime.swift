import Foundation

/// The JavaScript that runs a script flow inside Deckhand's own JavaScriptCore: the globals a flow uses (`console`, `process.env`,
/// `setTimeout`, `performance`) and the runner of one flow. Written for the flow format of agent-bridge
/// (https://github.com/avas-app/agent-bridge, `docs/flows.md`): `export const name`, `scenario` / `scenarios`, and
/// `export default async ({ call, step, expect, scenarios, bridge }) => {…}`, with the same helpers and the same table.
///
/// The native side gives it `__print(line)`, `__now()`, `__env`, `__tools` (the names of the tools of the app), `__startTimer(ms, fn)`
/// and `__call(tool, argsJSON, resolve, reject)`, which resolves with `{ value, ms, logs }` as JSON, or rejects with
/// `{ error, fromApp, logs }`.
enum ScriptFlowRuntime {
    static let source = #"""
    (function () {
        'use strict';
        const g = globalThis;
        const text = (value) => {
            if (typeof value === 'string') return value;
            if (value instanceof Error) return value.message;
            try { const json = JSON.stringify(value); return json === undefined ? String(value) : json; } catch (error) { return String(value); }
        };
        const format = (args) => args.map(text).join(' ');
        g.console = { log: (...args) => __print(format(args)), info: (...args) => __print(format(args)),
                      warn: (...args) => __print(format(args)), error: (...args) => __print(format(args)),
                      debug: (...args) => __print(format(args)) };
        g.process = { env: Object.assign({}, __env), argv: [], platform: 'darwin' };
        g.performance = { now: () => __now() };
        const live = new Set();
        let timerId = 0;
        g.setTimeout = (fn, ms, ...args) => {
            const id = ++timerId;
            live.add(id);
            __startTimer(Math.max(0, Number(ms) || 0), () => { if (live.delete(id)) fn(...args); });
            return id;
        };
        g.clearTimeout = (id) => { live.delete(id); };

        const deepMatches = (actual, expected) => {
            if (expected instanceof RegExp) return typeof actual === 'string' && expected.test(actual);
            if (Array.isArray(expected)) {
                return Array.isArray(actual) && actual.length === expected.length && expected.every((item, index) => deepMatches(actual[index], item));
            }
            if (expected && typeof expected === 'object') {
                const proto = Object.getPrototypeOf(expected);
                if (proto !== Object.prototype && proto !== null) {
                    throw new Error('A match can hold plain objects, arrays, values and RegExps');
                }
                return !!actual && typeof actual === 'object' && Object.entries(expected).every(([key, item]) => deepMatches(actual[key], item));
            }
            return Object.is(actual, expected);
        };

        const logLine = (entry) => {
            const where = entry.during ? ` during ${entry.during}` : entry.after ? ` after ${entry.after}` : '';
            const first = String(entry.message === undefined ? '' : entry.message).split('\n')[0];
            const shown = first.length > 300 ? `${first.slice(0, 300)}...` : first;
            return `! ${entry.level || 'error'}${where}: ${shown}`;
        };

        const MAX_SCREEN_LINES = 40;
        const screenLines = (snapshot) => {
            const lines = typeof snapshot === 'string' ? snapshot.split('\n')
                : snapshot && Array.isArray(snapshot.elements) ? snapshot.elements.map((element) => text(element)) : [];
            const shown = lines.slice(0, MAX_SCREEN_LINES);
            if (lines.length > MAX_SCREEN_LINES) shown.push(`... ${lines.length - MAX_SCREEN_LINES} more`);
            return shown;
        };

        const nativeCall = (tool, args) => new Promise((resolve, reject) => {
            __call(tool, JSON.stringify(args), (json) => resolve(JSON.parse(json)), (json) => {
                const failure = JSON.parse(json);
                const error = new Error(failure.error);
                error.fromApp = !!failure.fromApp;
                error.logs = failure.logs || [];
                reject(error);
            });
        });

        const scenariosOf = (flow, extra) => {
            const declared = [];
            if (flow.scenario !== undefined) declared.push(flow.scenario);
            if (Array.isArray(flow.scenarios)) declared.push(...flow.scenarios);
            const asScenario = (item) => {
                if (typeof item === 'string') return { name: item };
                if (item && typeof item === 'object' && typeof item.name === 'string') return item;
                throw new Error(`A flow's scenario is a name or { name, options }, not ${text(item)}`);
            };
            const added = (extra || []).map(asScenario);
            const names = new Set(added.map((item) => item.name));
            return [...declared.map(asScenario).filter((item) => !names.has(item.name)), ...added];
        };

        // Runs one flow module; resolves with what happened. Never rejects: a failure is in `error`.
        g.__runFlow = async (flow, options) => {
            const print = (line) => __print(line);
            const has = (name) => __tools.includes(name);
            let n = 0, total = 0, errors = 0, lost = false;
            const started = performance.now();
            const report = (logs) => {
                errors += logs.length;
                for (const entry of logs) print(`   ${logLine(entry)}`);
            };
            const timed = async (tool, ...args) => {
                try {
                    const result = await nativeCall(tool, args);
                    lost = false;
                    report(result.logs || []);
                    return result;
                } catch (error) {
                    lost = !(error && error.fromApp);
                    report((error && error.logs) || []);
                    throw error;
                }
            };
            const call = async (tool, ...args) => (await timed(tool, ...args)).value;
            const record = (label, ms) => {
                total += ms;
                n += 1;
                print(`${String(n).padStart(2, '0')} ${String(label).padEnd(30)} ${ms.toFixed(1).padStart(7)} ms`);
            };
            const step = async (label, tool, ...given) => {
                const args = given.length === 1 && Array.isArray(given[0]) ? given[0] : given;
                const result = await timed(tool, ...args);
                record(label, result.ms);
                return result.value;
            };
            const message = (error) => (error instanceof Error ? error.message : String(error));
            const expectApi = {
                text: async (target, extra) => {
                    await step(`expect text ${JSON.stringify(target)}`, 'screen.waitFor', target, extra || {}).catch((error) => {
                        throw new Error(`expected ${JSON.stringify(target)} on screen: ${message(error)}`);
                    });
                },
                gone: async (target, extra) => {
                    await step(`expect gone ${JSON.stringify(target)}`, 'screen.waitFor', target, Object.assign({}, extra, { gone: true })).catch((error) => {
                        throw new Error(`expected ${JSON.stringify(target)} to be off screen: ${message(error)}`);
                    });
                },
                route: async (pathname, extra) => {
                    const label = `expect route ${pathname}`;
                    const began = performance.now();
                    const deadline = began + ((extra && extra.timeoutMs) || 2000);
                    for (;;) {
                        const route = await call('router.current').catch((error) => {
                            record(label, performance.now() - began);
                            throw error;
                        });
                        if (route && route.pathname === pathname) return record(label, performance.now() - began);
                        if (performance.now() >= deadline) {
                            record(label, performance.now() - began);
                            throw new Error(`expected route ${pathname}, got ${route && route.pathname !== undefined ? route.pathname : text(route)}`);
                        }
                        await new Promise((resolve) => setTimeout(resolve, 50));
                    }
                },
                result: async (tool, args, match) => {
                    const value = await step(`expect ${tool}`, tool, args);
                    if (!deepMatches(value, match)) {
                        throw new Error(`expected ${tool} to match ${text(match)}, got ${text(value)}`);
                    }
                }
            };

            const outcome = { steps: 0, errors: 0, restoreErrors: [], total: 0, wall: 0, unreachable: false };
            const applied = {};
            try {
                if (typeof flow.default !== 'function') throw new Error('The flow has no default export: export default async ({ step, call, expect }) => { … }');
                const needs = scenariosOf(flow, options.scenarios);
                if (needs.length && !has('scenario.apply')) {
                    throw new Error(`The flow needs scenario "${needs[0].name}", but the app defines none`);
                }
                for (const need of needs) {
                    applied[need.name] = await step(`scenario ${need.name}`, 'scenario.apply', ...(need.options === undefined ? [need.name] : [need.name, need.options]));
                }
                await flow.default({
                    bridge: { tools: () => __tools.map((name) => ({ name })), call, timed, transport: 'deckhand' },
                    call, step, scenarios: applied, expect: expectApi
                });
            } catch (error) {
                outcome.error = message(error);
                if (!lost) {
                    const state = {};
                    if (has('screen.snapshot')) state.screen = await call('screen.snapshot').then(screenLines).catch(() => undefined);
                    if (has('router.current')) state.route = await call('router.current').catch(() => undefined);
                    if (state.route !== undefined) print(`   route: ${text(state.route)}`);
                    if (state.screen && state.screen.length) {
                        print('   on screen:');
                        for (const line of state.screen) print(`     ${line}`);
                    }
                    outcome.state = state;
                }
            }
            outcome.errors = errors;
            outcome.unreachable = lost;
            if (!lost && !options.keep && (has('bridge.restore'))) {
                try {
                    const result = await step('restore', 'bridge.restore');
                    for (const [name, value] of Object.entries(result || {})) {
                        const failure = value !== null && typeof value === 'object' ? value.error : undefined;
                        if (failure !== undefined) outcome.restoreErrors.push(`${name}: ${text(failure)}`);
                    }
                } catch (error) {
                    outcome.unreachable = lost;
                    outcome.restoreErrors.push(`bridge.restore: ${message(error)}`);
                }
                for (const failure of outcome.restoreErrors) print(`   ! restore failed: ${failure}`);
            }
            outcome.steps = n;
            outcome.total = total;
            outcome.wall = performance.now() - started;
            print(`${n} steps, ${total.toFixed(1)} ms in calls, ${outcome.wall.toFixed(0)} ms wall (deckhand)${errors ? `, ${errors} error${errors === 1 ? '' : 's'}` : ''}`);
            return JSON.stringify(outcome);
        };
    })();
    """#
}
