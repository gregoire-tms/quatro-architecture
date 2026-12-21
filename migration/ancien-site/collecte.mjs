// Collecte du contenu public de l'ancien site QuAtro (KiwiBO) : projets, news,
// photos originales. Usage :
//   node collecte.mjs <dossier de sortie> [--sans-photos]
// Le dossier reçoit projets.json, news.json et photos/{projets,news}/…
// Les fichiers déjà téléchargés sont conservés : on peut relancer sans tout refaire.

import fs from 'node:fs';
import path from 'node:path';

const BASE = 'https://www.quatroarchitecture.fr/';
const OUT = path.resolve(process.argv[2] || 'ancien-site');
const WITH_PHOTOS = !process.argv.includes('--sans-photos');

// Rubriques de l'ancien site → typologies et spécialités du nouveau site (slugs WordPress).
const CATEGORIES = {
  'bureaux': ['typologie', 'bureaux'],
  'centre-de-loisirs': ['typologie', 'centre-de-loisirs'],
  'college-lycee': ['typologie', 'college-et-lycee'],
  'collectivites': ['typologie', 'equipements'],
  'hotels': ['typologie', 'hotels'],
  'batiments-industriels': ['typologie', 'industrie-et-commerce'],
  'logements-collectifs': ['typologie', 'logements'],
  'petite-enfance': ['typologie', 'petite-enfance'],
  'restaurant-scolaire': ['typologie', 'scolaire'],
  'activites-maedicales-maisons-de-sante': ['typologie', 'sante'],
  'ecoles-colleges-lycees-restaurants-scolaires': ['typologie', 'scolaire'],
  'social': ['typologie', 'social-et-associatif'],
  'sports-stades': ['typologie', 'sports'],
  'urbain': ['typologie', 'urbain'],
  'eco-construction': ['specialite', 'ecoconstruction'],
  'bim': ['specialite', 'bim'],
  'patrimoine': ['specialite', 'patrimoine'],
  'conception-participative': ['specialite', 'conception-participative'],
};

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function get(url, binary = false) {
  for (let attempt = 1; ; attempt++) {
    try {
      const res = await fetch(url, { headers: { 'User-Agent': 'Mozilla/5.0 (migration du site QuAtro)' } });
      if (res.status === 404) return null;
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      return binary ? Buffer.from(await res.arrayBuffer()) : await res.text();
    } catch (err) {
      if (attempt >= 4) throw new Error(`${url} : ${err.message}`);
      await sleep(1500 * attempt);
    }
  }
}

const ENTITIES = { nbsp: ' ', amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", hellip: '…', rsquo: '’', lsquo: '‘', rdquo: '”', ldquo: '“', laquo: '«', raquo: '»', ndash: '–', mdash: '—', euro: '€', deg: '°', sup2: '²', oelig: 'œ', OElig: 'Œ', middot: '·', copy: '©', bull: '•', times: '×', iexcl: '¡', shy: '' };
function decode(text) {
  return text
    .replace(/&#x([0-9a-f]+);/gi, (_, h) => String.fromCodePoint(parseInt(h, 16)))
    .replace(/&#(\d+);/g, (_, d) => String.fromCodePoint(parseInt(d, 10)))
    .replace(/&([a-z]+\d?);/gi, (m, name) => {
      if (name in ENTITIES) return ENTITIES[name];
      const accent = /^([a-z])(acute|grave|circ|uml|cedil|tilde|ring|slash)$/i.exec(name);
      if (!accent) return m;
      const combining = { acute: '\u0301', grave: '\u0300', circ: '\u0302', uml: '\u0308', cedil: '\u0327', tilde: '\u0303', ring: '\u030A' }[accent[2]];
      return combining ? (accent[1] + combining).normalize('NFC') : m;
    })
    .replace(/\u00A0/g, ' ');
}

// HTML → lignes de texte (les balises de bloc et <br> deviennent des retours à la ligne).
function toLines(html) {
  const text = decode(
    html
      .replace(/<(script|style)[\s\S]*?<\/\1>/gi, '')
      .replace(/<br\s*\/?>/gi, '\n')
      .replace(/<\/?(p|div|h[1-6]|li|ul|ol|tr|table|blockquote)\b[^>]*>/gi, '\n')
      .replace(/<[^>]+>/g, '')
  );
  return text.split('\n').map((l) => l.replace(/[ \t]+/g, ' ').trim()).filter(Boolean);
}

function photoTimestamp(file) {
  const m = /^([0-9a-f]{8})[0-9a-f]{5}_/.exec(file);
  return m ? parseInt(m[1], 16) : null;
}

async function pool(items, size, worker) {
  let next = 0;
  await Promise.all(Array.from({ length: size }, async () => {
    while (next < items.length) {
      const i = next++;
      await worker(items[i], i);
    }
  }));
}

// ------------------------------------------------------------------ Projets
async function collectProjects() {
  const projects = new Map();
  for (const [slug, [kind, term]] of Object.entries(CATEGORIES)) {
    const html = await get(`${BASE}realisations/${slug}/`);
    const paths = [...html.matchAll(/href="realisation\/([^"/]+)\/"/g)].map((m) => m[1]);
    [...new Set(paths)].forEach((p, position) => {
      if (!projects.has(p)) projects.set(p, { slug: p, url: `${BASE}realisation/${p}/`, typologies: [], specialites: [], rubriques: [] });
      const project = projects.get(p);
      const list = kind === 'typologie' ? project.typologies : project.specialites;
      if (!list.includes(term)) list.push(term);
      project.rubriques.push({ rubrique: slug, position });
    });
  }
  console.log(`Projets trouvés : ${projects.size}`);

  const list = [...projects.values()];
  await pool(list, 4, async (p, i) => {
    const html = await get(p.url);
    const content = /<div class="realisationContenu"><h3>([\s\S]*?)<\/h3>(?:<h4>([\s\S]*?)<\/h4>)?/.exec(html) || [];
    p.titre = toLines(content[1] || '').join(' ');
    p.ville = toLines(content[2] || '').join(' ');

    const description = /<div class="realisationDescription">([\s\S]*?)<\/div>/.exec(html);
    p.description = [];
    if (description) {
      // Un paragraphe par <p> ; les <br> internes deviennent des retours à la ligne.
      for (const para of description[1].split(/<\/p>/i)) {
        const lines = toLines(para);
        if (lines.length) p.description.push(lines.join('\n'));
      }
    }

    p.infos = [];
    p.pdf = null;
    const infos = /<div class="realisationInfos">([\s\S]*?)<\/div>/.exec(html);
    if (infos) {
      const pdf = /href="(content\/diaporama_categorie\/[^"]+\.pdf)"/i.exec(infos[1]);
      if (pdf) p.pdf = BASE + pdf[1];
      // Deux écritures coexistent : « <strong>Libellé :</strong> valeur » et
      // « Libellé : <strong>valeur</strong> ». On raisonne donc ligne par ligne sur le texte.
      // Une ligne sans « : » prolonge la valeur précédente (listes de locaux, par exemple).
      const lines = toLines(infos[1].replace(/<a [\s\S]*?<\/a>/gi, ''));
      for (const line of lines) {
        const m = /^([^:]{2,60}?)\s*:\s*(.*)$/.exec(line);
        if (m) p.infos.push({ label: m[1].trim(), value: m[2].trim() });
        else if (p.infos.length) p.infos[p.infos.length - 1].value = `${p.infos[p.infos.length - 1].value} ${line}`.trim();
        else p.infos.push({ label: '', value: line });
      }
    }

    const files = [...html.matchAll(/href="content\/cache\/diaporama_photo\/1000x1000\/([^"]+)"/g)].map((m) => m[1]);
    p.photos = [...new Set(files)].map((file) => ({ file, url: `${BASE}content/diaporama_photo/${file}`, uploaded: photoTimestamp(file) }));
    if ((i + 1) % 25 === 0) console.log(`  ${i + 1} fiches lues`);
  });
  return list;
}

// ------------------------------------------------------------------ News
function parseDate(text) {
  const m = /^(\d{1,2})\.(\d{1,2})\.(\d{2}|\d{4})$/.exec(text.trim());
  if (!m) return null;
  const year = m[3].length === 2 ? 2000 + Number(m[3]) : Number(m[3]);
  return `${year}-${m[2].padStart(2, '0')}-${m[1].padStart(2, '0')}`;
}

function parseNewsChunk(html) {
  // Retire l'en-tête des publications collées depuis Facebook (nom de page, date relative).
  html = html
    .replace(/<div[^>]*story-subtitle[\s\S]*?<\/div>/gi, '')
    .replace(/<span class="text_exposed_hide">[\s\S]*?<\/span>/gi, '')
    .replace(/<abbr[\s\S]*?<\/abbr>/gi, '')
    .replace(/<img[^>]*src="https?:\/\/static\.xx\.fbcdn\.net[^"]*"[^>]*alt="([^"]*)"[^>]*>/gi, '$1')
    .replace(/<img[^>]*alt="([^"]*)"[^>]*src="https?:\/\/static\.xx\.fbcdn\.net[^"]*"[^>]*>/gi, '$1');

  // Suite de blocs : texte ou images, dans l'ordre.
  const blocks = [];
  const parts = html.split(/(<img\b[^>]*>)/i);
  for (const part of parts) {
    if (/^<img/i.test(part)) {
      const src = /src="([^"]+)"/i.exec(part)?.[1];
      if (src && /content\/filemanager\//.test(src)) {
        const url = new URL(src, BASE).href;
        const last = blocks[blocks.length - 1];
        if (last && last.type === 'images') last.images.push(url);
        else blocks.push({ type: 'images', images: [url] });
      }
      continue;
    }
    for (const line of toLines(part)) {
      if (/^[-–—.…]+$/.test(line)) continue;
      blocks.push({ type: 'text', text: line });
    }
  }
  return blocks;
}

async function collectNews() {
  const html = await get(`${BASE}pages/news/`);
  const start = html.indexOf('<div class="ariane">');
  const end = html.indexOf('<!-- /content -->');
  const body = html.slice(start, end > 0 ? end : undefined);
  const pieces = body.split(/<a name="(para-\d+)"><\/a>\s*<h3>([^<]*)<\/h3>/i);
  const news = [];
  for (let i = 1; i + 2 < pieces.length; i += 3) {
    const id = pieces[i];
    const date = parseDate(pieces[i + 1]);
    const blocks = parseNewsChunk(pieces[i + 2] || '');
    news.push({ id, date, dateTexte: pieces[i + 1], blocks });
  }
  console.log(`News trouvées : ${news.length}`);
  return news;
}

// ------------------------------------------------------------------ Photos
async function download(url, file) {
  if (fs.existsSync(file) && fs.statSync(file).size > 0) return 'déjà là';
  const data = await get(url, true);
  if (!data) return 'absente';
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file + '.part', data);
  fs.renameSync(file + '.part', file);
  return 'téléchargée';
}

async function main() {
  fs.mkdirSync(OUT, { recursive: true });
  const projects = await collectProjects();
  const news = await collectNews();
  fs.writeFileSync(path.join(OUT, 'projets.json'), JSON.stringify(projects, null, 2));
  fs.writeFileSync(path.join(OUT, 'news.json'), JSON.stringify(news, null, 2));

  if (!WITH_PHOTOS) return;
  const jobs = [];
  for (const p of projects) for (const ph of p.photos) jobs.push({ url: ph.url, file: path.join(OUT, 'photos', 'projets', p.slug, ph.file) });
  for (const n of news) for (const b of n.blocks) if (b.type === 'images') for (const url of b.images) jobs.push({ url, file: path.join(OUT, 'photos', 'news', decodeURIComponent(url.split('/').pop())) });
  const stats = {};
  let done = 0;
  await pool(jobs, 4, async (job) => {
    const result = await download(job.url, job.file).catch((err) => { console.log(`  échec ${err.message}`); return 'échec'; });
    stats[result] = (stats[result] || 0) + 1;
    if (++done % 100 === 0) console.log(`  ${done}/${jobs.length} photos`);
  });
  console.log('Photos :', stats);
}

main().catch((err) => { console.error(err); process.exit(1); });
