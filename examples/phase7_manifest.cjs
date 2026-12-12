const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { spawnSync } = require('node:child_process');

const sdk = path.resolve(__dirname, '../../..');
const excluded = new Set(['.git', '.build', '.jaiParserCache']);
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const selections = [
	['W2-tutorials',	'how_to',				false,	'001_first.jai'],
	['W2-invaders',		'examples/invaders',	true,	null],
	['W2-parser',		'modules/Jai_Parser',	false,	'parser.jai'],
	['W2-basic',		'modules/Basic',		false,	'module.jai'],
	['W3-codex-view',	'examples/codex_view',	true,	'src/main.jai'],
	['W3-parser',		'modules/Jai_Parser',	true,	'parser.jai'],
	['W3-vr',			'examples/VR',			true,	'jai_vr.jai'],
];
//TODO: why is this in JS and not in Jai?
function sources(root, recursive, relative = '') {
	const entries = [];
	for (const entry of fs.readdirSync(path.join(root, relative), { withFileTypes: true })) {
		if (excluded.has(entry.name) || entry.isSymbolicLink()) {
			continue;
		}


		const name = relative ? `${relative}/${entry.name}` : entry.name;
		if (entry.isDirectory() && recursive) {
			entries.push(...sources(root, recursive, name));
		}
		if (!entry.isFile() || !name.endsWith('.jai')) {
			continue;
		}


		const bytes = fs.readFileSync(path.join(root, name));
		entries.push({ name, bytes: bytes.length, sha256: sha256(bytes) });
	}

	return entries;
}

const workloads = selections.map(
	([id, directory, recursive, active]) => {
		const root = path.join(sdk, directory);
		if (!fs.lstatSync(root).isDirectory()) {
			throw new Error(`Not a regular directory: ${directory}`);
		}


		const files = sources(root, recursive).sort((left, right) => left.name < right.name ? -1 : Number(left.name > right.name));
		if (!files.length) {
			throw new Error(`Empty workload: ${id}`);
		}


		const activeFile = active || files[0].name;
		if (!files.some(file => file.name === activeFile)) {
			throw new Error(`Missing active file: ${id}/${activeFile}`);
		}


		const generatedBindings = id === 'W3-vr' ? files.filter(file => file.name.endsWith('/bindings.jai')).map(file => file.name) : [];
		return { id, directory, recursive, activeFile, generatedBindings, files };
	}
);

const inventory = `${JSON.stringify(
	{
		profile: 'phase7-source-inventory/1',
		excludedDirectories: [...excluded],
		fileSelection: 'regular .jai files only; no filesystem links or import traversal',
		workloads,
	},
	null,
	'\t'
)}\n`;
process.stdout.write(inventory);
const args = process.argv.slice(2);
if (args.length === 2 && ['--check-w2', '--check-w3'].includes(args[0])) {
	const executable = path.resolve(args[1]);
	const group = args[0] === '--check-w2' ? 'W2-' : 'W3-';
	for (const workload of workloads.filter(item => item.id.startsWith(group))) {
		for (const generated of [false, true]) {
			const files = workload.files.filter(file => workload.generatedBindings.includes(file.name) === generated);
			if (!files.length) {
				continue;
			}


			const directory = path.join(sdk, workload.directory);
			const paths = files.map(file => path.join(directory, file.name).split(path.sep).join('/'));
			process.stderr.write(`${workload.id}${generated ? ' (generated bindings)' : ''}: ${files.length} files\n`);
			const result = spawnSync(executable, ['--corpus-files', ...paths], { stdio: ['ignore', 2, 2] });
			if (result.error || result.status !== 0) {
				throw result.error || new Error(`Snapshot oracle failed: ${workload.id}`);
			}


			for (const [index, file] of files.entries()) {
				if (sha256(fs.readFileSync(paths[index])) !== file.sha256) {
					throw new Error(`Source changed during check: ${paths[index]}`);
				}
			}
		}
	}
} else if (args.length === 4 && args[0] === '--run-p1' && ['pilot', '1', '2'].includes(args[3])) {
	runP1(path.resolve(args[1]), path.resolve(args[2]), args[3]);
} else if (args.length === 4 && args[0] === '--run-p2' && ['pilot', '1', '2'].includes(args[3])) {
	runP1(path.resolve(args[1]), path.resolve(args[2]), args[3], true);
} else if (args.length === 4 && args[0] === '--run-p4' && ['pilot', '1', '2'].includes(args[3])) {
	runP4(path.resolve(args[1]), path.resolve(args[2]), args[3]);
} else if (args.length === 4 && args[0] === '--run-p5' && ['pilot', '1', '2'].includes(args[3])) {
	runP5(path.resolve(args[1]), path.resolve(args[2]), args[3]);
} else if (args.length) {
	throw new Error('Usage: node phase7_manifest.cjs [--check-w2|--check-w3 SNAPSHOT_TEST_EXE | --run-p1|--run-p2|--run-p4|--run-p5 EXE NEW_OUTPUT_DIR pilot|1|2]');
}

function runP5(executable, output, round) {
	const metrics = ['managed_bytes', 'represented_source_bytes', 'managed_peak_bytes', 'staging_peak_bytes', 'quarantine_peak_bytes', 'cleanup_bytes', 'staged_samples'];
	const pattern = new RegExp(`^P5 pilot ${metrics.map(metric => `${metric}=(\\d+)`).join(' ')}\\r?$`, 'gm');
	const warmups = round === 'pilot' ? 0 : 2;
	const trials = round === 'pilot' ? 1 : 21;
	const executableHash = sha256(fs.readFileSync(executable));
	const childArgs = ['--phase7-p5-pilot'];
	fs.mkdirSync(output);
	const journal = path.join(output, 'samples.jsonl');
	fs.writeFileSync(path.join(output, 'run.json'), JSON.stringify({
		round, warmups, trials, childArgs, executable: path.basename(executable), executableHash,
		platform: os.platform(), release: os.release(), arch: os.arch(), cpu: os.cpus()[0]?.model,
		logicalCpus: os.cpus().length, memoryBytes: os.totalmem(),
		storage: 'Local fixed NTFS, private PID-scoped store root; no OS-cold claim',
	}, null, '\t'));
	const measured = [];
	let failures = 0;
	for (let trial = 0; trial < warmups + trials; trial++) {
		const result = spawnSync(executable, childArgs, { encoding: 'utf8', timeout: 120000, windowsHide: true });
		const matches = [...(result.stdout || '').matchAll(pattern)];
		const values = matches.length === 1 ? matches[0].slice(1).map(Number) : null;
		const ok = result.status === 0 && !result.error && !!values && values.every(value => Number.isSafeInteger(value) && value > 0);
		const warmup = trial < warmups;
		fs.appendFileSync(journal, `${JSON.stringify({
			trial, warmup, ok, values: values && Object.fromEntries(metrics.map((metric, field) => [metric, values[field]])),
			status: result.status, signal: result.signal, error: result.error?.message || (ok ? null : 'Invalid sample or unsuccessful child'),
			stdout: result.stdout, stderr: result.stderr,
		})}\n`);
		if (!ok) {
			failures++;
		} else if (!warmup) {
			measured.push(values);
		}
	}
	const summary = Object.fromEntries(metrics.map((metric, field) => {
		const sorted = measured.map(values => values[field]).sort((a, b) => a - b);
		const mid = Math.floor(sorted.length / 2);
		const median = sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
		return [metric, { median: sorted.length ? median : null, p95: sorted[Math.ceil(0.95 * sorted.length) - 1] ?? null }];
	}));
	if (sha256(fs.readFileSync(executable)) !== executableHash) {
		throw new Error('Executable changed during trials');
	}
	fs.writeFileSync(path.join(output, 'summary.json'), JSON.stringify({ failures, count: measured.length, summary }, null, '\t'));
	if (failures) {
		process.exitCode = 1;
	}
}

function runP4(executable, output, round) {
	const variants = [ ['reuse', 'current'], ['fresh', 'current'], ['fresh', 'two-older'], ['reuse', 'two-older'] ];
	const metrics = ['upstreamPeakBytes', 'processPeakWorkingSetBytes', 'processPeakPagefileBytes'];
	const warmups = round === 'pilot' ? 0 : 2;
	const trials = round === 'pilot' ? 1 : 21;
	const executableHash = sha256(fs.readFileSync(executable));
	fs.mkdirSync(output);
	const journal = path.join(output, 'samples.jsonl');
	fs.writeFileSync(path.join(output, 'run.json'), JSON.stringify({
		round, warmups, trials, cycles: 64, documents: 8, executable: path.basename(executable), executableHash,
		platform: os.platform(), release: os.release(), arch: os.arch(), cpu: os.cpus()[0]?.model,
		logicalCpus: os.cpus().length, memoryBytes: os.totalmem(),
	}, null, '\t'));
	const measured = variants.map(() => []);
	let failures = 0;
	for (let trial = 0; trial < warmups + trials; trial++) {
		for (let position = 0; position < variants.length; position++) {
			const index = (trial + position + (round === '2' ? 2 : 0)) % variants.length;
			const [mode, leases] = variants[index];
			const result = spawnSync(executable, ['--phase7-p4-stress', mode, leases], { encoding: 'utf8', timeout: 120000, windowsHide: true });
			const matches = [...(result.stdout || '').matchAll(/^P4 mode=(reuse|fresh) cycles=64 older_leases=(0|2) upstream_peak_bytes=(\d+) process_peak_working_set_bytes=(\d+) process_peak_pagefile_bytes=(\d+) final_upstream_bytes=0\r?$/gm)];
			const match = matches.length === 1 && matches[0][1] === mode && matches[0][2] === (leases === 'current' ? '0' : '2') ? matches[0] : null;
			const values = match?.slice(3).map(Number);
			const ok = result.status === 0 && !result.error && !!values && values.every(value => Number.isSafeInteger(value) && value > 0);
			const warmup = trial < warmups;
			fs.appendFileSync(journal, `${JSON.stringify({
				trial, position, warmup, mode, leases, ok,
				peaks: values && Object.fromEntries(metrics.map((metric, field) => [metric, values[field]])),
				status: result.status, signal: result.signal, error: result.error?.message || (ok ? null : 'Invalid sample or unsuccessful child'),
				stdout: result.stdout, stderr: result.stderr,
			})}\n`);
			if (!ok) {
				failures++;
			} else if (!warmup) {
				measured[index].push(values);
			}
		}
	}

	const summary = variants.map(([mode, leases], index) => ({
		mode, leases, count: measured[index].length,
		peaks: Object.fromEntries(metrics.map((metric, field) => {
			const sorted = measured[index].map(values => values[field]).sort((a, b) => a - b);
			const mid = Math.floor(sorted.length / 2);
			const median = sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
			return [metric, { median: sorted.length ? median : null, p95: sorted[Math.ceil(0.95 * sorted.length) - 1] ?? null }];
		})),
	}));
	const comparisons = ['current', 'two-older'].map(leases => {
		const fresh = summary.find(item => item.mode === 'fresh' && item.leases === leases);
		const reuse = summary.find(item => item.mode === 'reuse' && item.leases === leases);
		return { leases, freshMinusReuse: Object.fromEntries(metrics.map(metric => [metric, Object.fromEntries(['median', 'p95'].map(stat => {
			const baseline = fresh.peaks[metric][stat];
			const candidate = reuse.peaks[metric][stat];
			return [stat, baseline === null || candidate === null ? null : { bytes: baseline - candidate, fractionOfFresh: (baseline - candidate) / baseline }];
		}))])) };
	});
	if (sha256(fs.readFileSync(executable)) !== executableHash) {
		throw new Error('Executable changed during trials');
	}
	fs.writeFileSync(path.join(output, 'summary.json'), JSON.stringify({ failures, summary, comparisons }, null, '\t'));
	if (failures) {
		process.exitCode = 1;
	}
}


function parseP2Samples(stdout, mode, stages) {
	const labels = ['elapsedNs', 'parseNs', 'snapshotNs', 'indexNs', 'publicationNs'];
	const matches = [...stdout.matchAll(/^P2 sample mode=(reuse|fresh) stage=(\w+) elapsed_ns=(\d+) parse_ns=(\d+) snapshot_ns=(\d+) index_ns=(\d+) publication_ns=(\d+)\r?$/gm)];
	const teardown = [...stdout.matchAll(/^P2 teardown_ns=(\d+)\r?$/gm)];
	if (matches.length !== stages.length || teardown.length !== 1 || !Number.isSafeInteger(Number(teardown[0][1]))) {
		return null;
	}
	const samples = [];
	for (const [index, match] of matches.entries()) {
		const values = match.slice(3).map(Number);
		if (match[1] !== mode || match[2] !== stages[index] || !values.every(Number.isSafeInteger)) {
			return null;
		}
		samples.push({ stage: match[2], ...Object.fromEntries(labels.map((label, field) => [label, values[field]])) });
	}
	return { samples, teardownNs: Number(teardown[0][1]) };
}

function runP1(executable, output, round, edits = false) {
	const stages = ['body', 'interface', 'layout', 'malformed', 'repair'];
	const candidateMode = edits ? 'reuse' : 'resident';
	const pilot = round === 'pilot';
	const warmups = pilot ? 0 : 2;
	const trials = pilot ? 1 : 21;
	const executableHash = sha256(fs.readFileSync(executable));
	fs.mkdirSync(output);
	fs.writeFileSync(path.join(output, 'manifest.json'), inventory);
	const cpu = os.cpus()[0];
	const header = {
		profile: edits
			? 'phase7-p2-trials/1'
			: 'phase7-p1-trials/1',
		round, warmups, trials,
		startedUtc: new Date().toISOString(),
		manifestSha256: sha256(inventory),
		executable,
		executableSha256: executableHash,
		node: process.version,
		limits: {
			ownedBytes: 2 ** 31,
			retainedSourceBytes: 32 * 2 ** 20,
			otherCeilings: 2 ** 20
		},
		host: {
			platform: os.platform(),
			release: os.release(),
			arch: os.arch(),
			cpu: cpu?.model,
			logicalCpus: os.cpus().length,
			memoryBytes: os.totalmem()
		},
	};

	fs.writeFileSync(path.join(output, 'run.json'), JSON.stringify(header, null, '\t'));
	const journal = path.join(output, 'samples.jsonl');
	const summaries = [];
	let failures = 0;
	for (const workload of workloads) {
		for (const generated of [false, true]) {
			const files = workload.files.filter(file => workload.generatedBindings.includes(file.name) === generated);
			if (!files.length) {
				continue;
			}


			const group = generated ? `${workload.id}-generated` : workload.id;
			const active = generated ? files[0].name : workload.activeFile;
			if (!files.some(file => file.name === active)) {
				throw new Error(`Missing active file in ${group}: ${active}`);
			}


			const root = path.join(output, group);
			for (const file of files) {
				const target = path.join(root, file.name);
				const bytes = fs.readFileSync(path.join(sdk, workload.directory, file.name));
				if (sha256(bytes) !== file.sha256) {
					throw new Error(`Source changed before staging: ${group}/${file.name}`);
				}


				fs.mkdirSync(path.dirname(target), { recursive: true });
				fs.writeFileSync(target, bytes, { flag: 'wx' });
			}


			const measured = { [candidateMode]: [], fresh: [] };
			const editTimings = Object.fromEntries(stages.map(stage => [stage, { reuse: [], fresh: [] }]));
			for (let pair = 0; pair < warmups + trials; pair++) {
				const firstFresh = (pair + Number(round === '2')) % 2 !== 0;
				for (const mode of firstFresh ? ['fresh', candidateMode] : [candidateMode, 'fresh']) {
					const result = spawnSync(
						executable,
						[
							edits
								? '--phase7-p2-trial'
								: '--phase7-p1-trial',
							mode,
							root.replaceAll('\\', '/'),
							active,
							...files.map(file => file.name)
						],
						{
							encoding: 'utf8',
							timeout: 120000,
							windowsHide: true,
						}
					);
					if (edits) {
						const timing = parseP2Samples(result.stdout || '', mode, stages);
						const warmup = pair < warmups;
						const ok = result.status === 0 && !result.error && timing !== null;
						fs.appendFileSync(journal, `${JSON.stringify({
							group, pair, warmup, mode, ok, timing, status: result.status, signal: result.signal,
							error: result.error?.message || (ok ? null : 'Invalid sample or unsuccessful child'),
							stdout: result.stdout, stderr: result.stderr,
						})}\n`);
						if (!ok) {
							failures++;
						} else if (!warmup) {
							for (const sample of timing.samples) {
								editTimings[sample.stage][mode].push(sample.elapsedNs);
							}
						}
						continue;
					}


					const matches = [...(result.stdout || '').matchAll(/^P1 sample mode=(resident|fresh) elapsed_ns=(\d+) parse_ns=(\d+) snapshot_ns=(\d+) index_ns=(\d+) publication_ns=(\d+) teardown_ns=(\d+)\r?$/gm)];
					const timing = matches.length === 1 && matches[0][1] === mode ? matches[0].slice(2).map(Number) : null;
					const [elapsedNs, parseNs, snapshotNs, indexNs, publicationNs, teardownNs] = timing || [];
					const warmup = pair < warmups;
					const ok = result.status === 0 && !result.error && timing !== null && timing.every(Number.isSafeInteger);
					fs.appendFileSync(
						journal,
						`${JSON.stringify(
							{
								group, pair, warmup, mode, ok, elapsedNs, parseNs, snapshotNs, indexNs, publicationNs, teardownNs,
								status: result.status,
								signal: result.signal,
								error: result.error?.message || (ok ? null : 'Invalid sample or unsuccessful child'),
								stdout: result.stdout,
								stderr: result.stderr,
							}
						)}\n`);
					if (!ok) {
						failures++;
					} else if (!warmup) {
						measured[mode].push(elapsedNs);
					}
				}
			}


			for (const file of files) {
				if (sha256(fs.readFileSync(path.join(sdk, workload.directory, file.name))) !== file.sha256
					|| sha256(fs.readFileSync(path.join(root, file.name))) !== file.sha256
				) {
					throw new Error(`Source changed during trials: ${group}/${file.name}`);
				}
			}


			const stats = values => {
				const sorted = [...values].sort((a, b) => a - b);
				const middle = Math.floor(sorted.length / 2);
				if (!sorted.length) {
					return { count: 0, medianNs: null, p95Ns: null };
				}


				return {
					count: sorted.length,
					medianNs: sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2,
					p95Ns: sorted[Math.ceil(0.95 * sorted.length) - 1],
				};
			};

			const delta = (reuse, baseline) => reuse === null || baseline === null
				? null
				: {
					ns: baseline - reuse,
					fractionOfFresh: baseline ? (baseline - reuse) / baseline : null,
				};
			if (edits) {
				for (const stage of stages) {
					const reuse = stats(editTimings[stage].reuse);
					const fresh = stats(editTimings[stage].fresh);
					summaries.push({ group, active, files: files.length, stage, reuse, fresh, freshMinusReuse: {
						median: delta(reuse.medianNs, fresh.medianNs),
						p95: delta(reuse.p95Ns, fresh.p95Ns),
					} });
				}
				process.stderr.write(`${group}: ${editTimings.body.reuse.length}/${editTimings.body.fresh.length} usable reuse/fresh sequences\n`);
				continue;
			}


			const resident = stats(measured.resident);
			const fresh = stats(measured.fresh);
			summaries.push(
				{
					group, active,
					files: files.length,
					resident, fresh,
					freshMinusResident: {
						median: delta(resident.medianNs, fresh.medianNs),
						p95: delta(resident.p95Ns, fresh.p95Ns)
					},
				}
			);
			process.stderr.write(`${group}: ${measured.resident.length}/${measured.fresh.length} usable resident/fresh samples\n`);
		}
	}


	if (sha256(fs.readFileSync(executable)) !== executableHash) {
		throw new Error('Executable changed during trials');
	}


	fs.writeFileSync(path.join(output, 'summary.json'), JSON.stringify({ failures, summaries }, null, '\t'));
	if (failures) {
		process.exitCode = 1;
	}
}
