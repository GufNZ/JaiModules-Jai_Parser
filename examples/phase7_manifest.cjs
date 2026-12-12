const fs = require('node:fs');
const path = require('node:path');
const { createHash } = require('node:crypto');

const sdk = path.resolve(__dirname, '../../..');
const excluded = new Set(['.git', '.build', '.jaiParserCache']);
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const selections = [
	['W2-tutorials',	'how_to',				false,	'001_first.jai'],
	['W2-invaders',		'examples/invaders',	true,	null],
	['W2-parser',		'modules/Jai_Parser',	false,	'parser.jai'],
	['W2-basic',		'modules/Basic',		false,	'module.jai'],
	['W3-codex-view',	'examples/codex_view',	true,	'src/main.jai'],
	['W3-vr',			'examples/VR',			true,	'jai_vr.jai'],
];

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

process.stdout.write(
	`${JSON.stringify(
		{
			profile: 'phase7-source-inventory/1',
			excludedDirectories: [...excluded],
			fileSelection: 'regular .jai files only; no filesystem links or import traversal',
			workloads,
		},
		null,
		'\t'
	)}\n`
);
