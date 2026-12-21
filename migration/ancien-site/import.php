<?php
/**
 * Import du contenu de l'ancien site (collecté par collecte.mjs) dans WordPress.
 *
 *   wp eval-file migration/ancien-site/import.php <dossier> [projets] [news] [limit=N] [from=N] [to=N]
 *
 * Sans « projets » ni « news », importe les deux. from et to (exclu) limitent l'import
 * à une tranche de la liste, pour lancer plusieurs imports en parallèle sur des tranches
 * distinctes : la réduction des photos est longue. Le script peut être relancé :
 * les projets sont retrouvés par leur ancienne URL, les news par leur ancre et les
 * photos par leur nom de fichier d'origine. Une photo n'est donc jamais importée deux fois.
 *
 * Les photos sont réduites à 1920 px de côté maximum avant import ; les originaux
 * restent dans le dossier de collecte.
 */

if (!defined('WP_CLI') || !WP_CLI) {
    exit;
}

require_once ABSPATH . 'wp-admin/includes/file.php';
require_once ABSPATH . 'wp-admin/includes/media.php';
require_once ABSPATH . 'wp-admin/includes/image.php';

const QUATRO_IMPORT_MAX_SIDE = 1920;
const QUATRO_IMPORT_QUALITY = 80;
const QUATRO_OLD_BASE = 'https://www.quatroarchitecture.fr/';

$dir = rtrim((string) ($args[0] ?? ''), '/\\');
if ($dir === '' || !is_file("$dir/projets.json")) {
    WP_CLI::error('Indiquez le dossier qui contient projets.json et news.json.');
}
$options = array_slice($args, 1);
$limit = 0;
$from = 0;
$to = 0;
foreach ($options as $option) {
    if (preg_match('/^(limit|from|to)=(\d+)$/', $option, $m)) {
        ${$m[1]} = (int) $m[2];
    }
}
$do_projects = in_array('projets', $options, true) || !in_array('news', $options, true);
$do_news = in_array('news', $options, true) || !in_array('projets', $options, true);

// L'import génère beaucoup de requêtes : on évite de tout garder en mémoire.
wp_suspend_cache_addition(true);
wp_defer_term_counting(true);

/* ---------------------------------------------------------------- Outils */

function quatro_import_text(string $text): string
{
    $text = trim(preg_replace('/[ \t]+/u', ' ', $text));
    // ''Ile d'Or'' ou ‘‘Colombier’’ → « Ile d'Or »
    $text = preg_replace("/(?:''|‘‘|’’)\s*(.+?)\s*(?:''|’’)/u", '« $1 »', $text);
    return $text;
}

function quatro_import_paragraph(string $text): string
{
    // Une adresse seule devient un lien vers l'article.
    if (preg_match('~^https?://(?:www\.)?([^/\s]+)\S*$~', trim($text), $m)) {
        $html = '<a href="' . esc_url(trim($text)) . '">Lire l’article sur ' . esc_html($m[1]) . '</a>';
        return "<!-- wp:paragraph -->\n<p>$html</p>\n<!-- /wp:paragraph -->";
    }
    $html = implode('<br>', array_map('esc_html', explode("\n", quatro_import_text($text))));
    return "<!-- wp:paragraph -->\n<p>$html</p>\n<!-- /wp:paragraph -->";
}

function quatro_import_image_block(int $id, string $size = 'large'): string
{
    $src = wp_get_attachment_image_url($id, $size);
    $alt = (string) get_post_meta($id, '_wp_attachment_image_alt', true);
    $attrs = wp_json_encode(['lightbox' => ['enabled' => true], 'id' => $id, 'sizeSlug' => $size, 'linkDestination' => 'none']);
    return "<!-- wp:image $attrs -->\n"
        . '<figure class="wp-block-image size-' . esc_attr($size) . '"><img src="' . esc_url($src) . '" alt="' . esc_attr($alt) . '" class="wp-image-' . $id . '"/></figure>'
        . "\n<!-- /wp:image -->";
}

function quatro_import_gallery_block(array $ids, bool $crop = false): string
{
    $attrs = wp_json_encode(['linkTo' => 'none', 'sizeSlug' => 'large'] + ($crop ? [] : ['imageCrop' => false]));
    $class = 'wp-block-gallery has-nested-images columns-default' . ($crop ? ' is-cropped' : '');
    $images = implode("\n\n", array_map('quatro_import_image_block', $ids));
    return "<!-- wp:gallery $attrs -->\n<figure class=\"$class\">$images</figure>\n<!-- /wp:gallery -->";
}

/** Retrouve ou importe une photo ; renvoie l'ID de la pièce jointe, ou 0. */
function quatro_import_photo(string $source, string $key, string $name, int $parent, string $alt): int
{
    // L'hébergeur du site de test (InfinityFree) refuse toute adresse contenant « chat » en
    // minuscules (Bichat, château…) : la majuscule suffit à passer.
    $name = str_replace('chat', 'Chat', $name);
    static $known = null;
    if ($known === null) {
        global $wpdb;
        $known = [];
        foreach ($wpdb->get_results("SELECT post_id, meta_value FROM {$wpdb->postmeta} WHERE meta_key = '_quatro_old_photo'") as $row) {
            $known[$row->meta_value] = (int) $row->post_id;
        }
    }
    if (isset($known[$key]) && get_post($known[$key])) {
        return $known[$key];
    }
    // Photo importée entre-temps par un autre import lancé en parallèle ?
    global $wpdb;
    $existing = (int) $wpdb->get_var($wpdb->prepare(
        "SELECT pm.post_id FROM {$wpdb->postmeta} pm JOIN {$wpdb->posts} p ON p.ID = pm.post_id WHERE pm.meta_key = '_quatro_old_photo' AND pm.meta_value = %s LIMIT 1",
        $key
    ));
    if ($existing) {
        return $known[$key] = $existing;
    }
    if (!is_file($source) || filesize($source) === 0) {
        WP_CLI::warning("Photo absente : $source");
        return 0;
    }

    $editor = wp_get_image_editor($source);
    if (is_wp_error($editor)) {
        WP_CLI::warning("Photo illisible ($source) : " . $editor->get_error_message());
        return 0;
    }
    $editor->maybe_exif_rotate();
    $size = $editor->get_size();
    if (max($size['width'], $size['height']) > QUATRO_IMPORT_MAX_SIDE) {
        $editor->resize(QUATRO_IMPORT_MAX_SIDE, QUATRO_IMPORT_MAX_SIDE, false);
    }
    $editor->set_quality(QUATRO_IMPORT_QUALITY);

    $extension = strtolower(pathinfo($source, PATHINFO_EXTENSION));
    $mime = in_array($extension, ['png', 'gif', 'webp'], true) ? "image/$extension" : 'image/jpeg';
    $extension = $mime === 'image/jpeg' ? 'jpg' : $extension;
    $temp = get_temp_dir() . 'quatro-import-' . wp_generate_password(8, false) . '.' . $extension;
    $saved = $editor->save($temp, $mime);
    if (is_wp_error($saved)) {
        WP_CLI::warning("Photo non convertie ($source) : " . $saved->get_error_message());
        return 0;
    }

    $file = ['name' => sanitize_file_name($name . '.' . $extension), 'tmp_name' => $saved['path']];
    $id = media_handle_sideload($file, $parent, $alt);
    if (is_file($saved['path'])) {
        @unlink($saved['path']);
    }
    if (is_wp_error($id)) {
        WP_CLI::warning("Import impossible ($source) : " . $id->get_error_message());
        return 0;
    }
    update_post_meta($id, '_quatro_old_photo', $key);
    update_post_meta($id, '_wp_attachment_image_alt', $alt);
    $known[$key] = $id;
    return $id;
}

function quatro_import_find(string $meta_key, string $value, string $post_type): int
{
    $ids = get_posts([
        'post_type'      => $post_type,
        'post_status'    => 'any',
        'meta_key'       => $meta_key,
        'meta_value'     => $value,
        'fields'         => 'ids',
        'posts_per_page' => 1,
    ]);
    return $ids ? (int) $ids[0] : 0;
}

/* ---------------------------------------------------------------- Projets */

/** Fiche technique de l'ancien site → champs du nouveau site. */
function quatro_import_project_meta(array $infos): array
{
    $meta = [];
    $team = [];
    $program = [];
    $set = static function (string $key, string $value) use (&$meta): void {
        if ($value !== '' && $value !== '-' && empty($meta[$key])) {
            $meta[$key] = $value;
        }
    };

    foreach ($infos as $info) {
        $label = trim($info['label']);
        $value = quatro_import_text(rtrim(trim($info['value']), ', '));
        $norm = remove_accents(mb_strtolower(str_replace(['’', 'œ'], ["'", 'oe'], $label)));
        $norm = trim(preg_replace('/[^a-z ]+/', ' ', $norm));
        $norm = preg_replace('/\s+/', ' ', $norm);

        // « 2021 Surface hors-oeuvre brute : 1 146 m² » : deux informations sur une ligne.
        if (preg_match('/^(.*?\d{4})\s*(?:surface[^:]*|sdp)\s*:\s*(.+)$/iu', $value, $m)) {
            $value = trim($m[1]);
            $set('_quatro_surface', trim($m[2]));
        }

        switch (true) {
            case $norm === 'maitre d ouvrage' || $norm === 'moa':
                $set('_quatro_client', $value);
                break;
            case $norm === 'maitre d ouvrage delegue':
                $team[] = "Maîtrise d’ouvrage déléguée : $value";
                break;
            case $norm === 'maitre d oeuvre' || $norm === 'moe':
                if (!preg_match('/^quatro architecture\.?$/i', $value)) {
                    $team[] = "Maîtrise d’œuvre : $value";
                }
                break;
            case in_array($norm, ['b e t', 'bet', 'b et'], true):
                $team[] = "Bureaux d’études : $value";
                break;
            case $norm === 'partenariat':
                $team[] = "Partenaires : $value";
                break;
            case $norm === 'mission' || $norm === 'missions':
                $set('_quatro_mission', $value);
                break;
            case $norm === 'cout des travaux' || $norm === 'cout':
                $set('_quatro_budget', $value);
                break;
            case in_array($norm, ['annee', 'livraison', 'date d achevement'], true):
                $set('_quatro_year', $value);
                break;
            case str_starts_with($norm, 'surface'):
                $set('_quatro_surface', $value);
                break;
            case $norm === 'consistance' || $norm === 'cconsistance':
                array_unshift($program, $value);
                break;
            case $norm === 'descriptif sommaire' || $norm === 'capacite d accueil':
                $program[] = $value;
                break;
            case str_starts_with($norm, 'duree'):
                $set('_quatro_duration', $value);
                break;
            case $norm === 'avancement':
                // Le statut n'est affiché que si QuAtro le confirme : on le garde de côté.
                $set('_quatro_old_status', $value);
                break;
            case $label === '':
                $program[] = $value;
                break;
            default:
                // Libellé inattendu (souvent une ligne coupée de la liste des bureaux d'études).
                $team[] = "$label : $value";
        }
    }

    if ($team) {
        $meta['_quatro_team'] = implode("\n", $team);
    }
    if ($program) {
        $meta['_quatro_program'] = implode("\n", array_unique($program));
    }
    return $meta;
}

/** Date de classement : l'année du projet si elle est connue, sinon la date de mise en ligne. */
function quatro_import_project_date(array $project, array $meta): string
{
    if (!empty($meta['_quatro_year']) && preg_match_all('/(19|20)\d{2}/', $meta['_quatro_year'], $m)) {
        return max($m[0]) . '-07-01 12:00:00';
    }
    $stamps = array_filter(array_column($project['photos'], 'uploaded'));
    if ($stamps) {
        return wp_date('Y-m-d H:i:s', (int) min($stamps));
    }
    return '2014-09-19 12:00:00';
}

function quatro_import_projects(array $projects, string $dir, int $limit): void
{
    $specialty_pages = [];
    $count = 0;
    $total = count($projects);

    if (!term_exists('social-et-associatif', 'typologie')) {
        wp_insert_term('Social et associatif', 'typologie', ['slug' => 'social-et-associatif']);
    }

    foreach ($projects as $index => $project) {
        // Les pages de présentation des spécialités n'ont aucune typologie : elles
        // deviennent la description de la spécialité.
        if (!$project['typologies']) {
            $specialty_pages[] = $project;
            continue;
        }
        if ($limit && $count >= $limit) {
            break;
        }
        $count++;

        $old_url = $project['url'];
        $title = quatro_import_text($project['titre']);
        $meta = quatro_import_project_meta($project['infos']);
        $meta['_quatro_location'] = quatro_import_text($project['ville']);
        $meta['_quatro_old_url'] = $old_url;

        $post_id = quatro_import_find('_quatro_old_url', $old_url, 'realisation');
        $postarr = [
            'ID'           => $post_id,
            'post_type'    => 'realisation',
            'post_status'  => 'publish',
            'post_title'   => $title,
            'post_name'    => trim($project['slug'], '-'),
            'post_date'    => quatro_import_project_date($project, $meta),
            'post_content' => '',
            'post_author'  => 1,
        ];
        $post_id = $post_id ? wp_update_post(wp_slash($postarr), true) : wp_insert_post(wp_slash($postarr), true);
        if (is_wp_error($post_id)) {
            WP_CLI::warning("$title : " . $post_id->get_error_message());
            continue;
        }

        // Champs : on remplace tout ce qui vient de l'ancien site.
        foreach (['_quatro_client', '_quatro_mission', '_quatro_budget', '_quatro_year', '_quatro_surface', '_quatro_team', '_quatro_program', '_quatro_duration', '_quatro_old_status', '_quatro_location', '_quatro_old_url'] as $key) {
            if (isset($meta[$key]) && $meta[$key] !== '') {
                update_post_meta($post_id, $key, wp_slash($meta[$key]));
            } else {
                delete_post_meta($post_id, $key);
            }
        }
        wp_set_object_terms($post_id, $project['typologies'], 'typologie');
        wp_set_object_terms($post_id, $project['specialites'], 'specialite');

        // Photos : la première sert de couverture, les autres forment la galerie.
        $ids = [];
        foreach ($project['photos'] as $n => $photo) {
            $clean = preg_replace('/^[0-9a-f]{13}_/', '', pathinfo($photo['file'], PATHINFO_FILENAME));
            $name = trim($project['slug'], '-') . '-' . ($n + 1) . '-' . $clean;
            $id = quatro_import_photo("$dir/photos/projets/{$project['slug']}/{$photo['file']}", $photo['file'], $name, $post_id, $title);
            if ($id) {
                $ids[] = $id;
            }
        }
        if ($ids) {
            set_post_thumbnail($post_id, $ids[0]);
        } else {
            delete_post_thumbnail($post_id);
        }

        $blocks = array_map('quatro_import_paragraph', $project['description']);
        if (count($ids) > 1) {
            $blocks[] = quatro_import_gallery_block(array_slice($ids, 1));
        }
        wp_update_post(wp_slash(['ID' => $post_id, 'post_content' => implode("\n\n", $blocks)]));

        WP_CLI::log(sprintf('[%d/%d] %s — %d photo(s)', $index + 1, $total, $title, count($ids)));
    }

    foreach ($specialty_pages as $page) {
        $term = get_term_by('slug', $page['specialites'][0] ?? '', 'specialite');
        if ($term && $page['description']) {
            wp_update_term($term->term_id, 'specialite', ['description' => implode("\n\n", array_map('quatro_import_text', $page['description']))]);
            WP_CLI::log("Spécialité « {$term->name} » : description reprise de l’ancien site.");
        }
    }
}

/* ---------------------------------------------------------------- News */

function quatro_import_news_title(array &$texts, string $date): string
{
    $title = '';
    if ($texts && preg_match('/^laur[ée]at(e|s)?\s*!*\s*$/iu', $texts[0])) {
        array_shift($texts);
        $title = 'Lauréat' . ($texts ? ' : ' . array_shift($texts) : '');
    } elseif ($texts) {
        $title = array_shift($texts);
    }
    $title = quatro_import_text($title);
    if ($title === '') {
        return 'News du ' . wp_date('d.m.Y', strtotime($date));
    }
    if (mb_strlen($title) > 110) {
        // Titre trop long (texte collé depuis Facebook) : on le garde en entier dans le corps.
        array_unshift($texts, $title);
        $title = wp_trim_words($title, 12, '…');
    }
    return $title;
}

function quatro_import_news(array $news, string $dir, int $limit): void
{
    $count = 0;
    $total = count($news);
    foreach ($news as $index => $item) {
        if ($limit && $count >= $limit) {
            break;
        }
        $count++;

        // Quelques news de l'ancien site collent plusieurs lignes sans séparation : texte rétabli à la main.
        $fixes = [
            'para-214' => ['Réhabilitation extension d’une crèche de 35 berceaux et CCAS', 'L’Isle-Adam (95)', 'Dossier PRO en cours'],
            'para-213' => ['Tribune du stade Gaston-Arbouin', 'Troyes (10)', 'Maquette en cours'],
            'para-195' => ['École élémentaire', 'Lardy (91)', 'APS en cours'],
            'para-193' => ['Crèche de 40 berceaux et SAF', 'Quincy-sous-Sénart (91)', 'ACT en cours'],
            'para-186' => ['Lauréat !', 'Construction de la tribune de rugby du stade Léon-Bonvoisin', 'Vincennes (94)', 'Équipe : QuAtro Architecture, Combiosol, Laurent Strangolino, Eurocerce, J2DAO'],
            // Articles du Berry républicain dont l'ancien site n'affichait que l'adresse.
            'para-157' => ['Dans la presse : les travaux du groupe scolaire Tunnel-Château en cinq points', 'Vierzon (18)', 'Vue de l’extension qui doit voir le jour au centre des bâtiments existants, rue de la Poterie. © QuAtro Architecture', 'https://www.leberry.fr/vierzon-18100/actualites/les-travaux-du-groupe-scolaire-tunnel-chateau-de-vierzon-en-cinq-points_13600259/'],
            'para-148' => ['Dans la presse : projet îlot Brunet-Rollinat, l’architecte s’explique', 'Vierzon (18)', 'https://www.leberry.fr/vierzon/travaux-urbanisme/2019/02/08/projet-ilot-brunet-rollinat-l-architecte-s-explique_13130470.html'],
        ];
        // Adresses sans « chat » en minuscules, refusées par l'hébergeur du site de test.
        $slugs = [
            'para-157' => 'dans-la-presse-les-travaux-du-groupe-scolaire-tunnel-en-cinq-points',
            'para-152' => 'appel-doffre-remporte-renovation-extension-groupe-scolaire-tunnel-vierzon',
        ];
        $texts = $fixes[$item['id']] ?? [];
        $source_blocks = isset($fixes[$item['id']]) ? [] : $item['blocks'];
        foreach ($source_blocks as $block) {
            if ($block['type'] !== 'text') {
                continue;
            }
            // « Foyer Adoma Flora TristanBourges (18) » : ville collée à la ligne précédente.
            if (preg_match('/^(.*\p{Ll}[.!»)]?)(\p{Lu}[\p{L}\'’ -]+\(\d{2,3}\))$/u', $block['text'], $m)) {
                array_push($texts, trim($m[1]), $m[2]);
            } else {
                $texts[] = $block['text'];
            }
        }
        $title = quatro_import_news_title($texts, $item['date']);

        $post_id = quatro_import_find('_quatro_old_news', $item['id'], 'post');
        $postarr = [
            'ID'           => $post_id,
            'post_type'    => 'post',
            'post_status'  => 'publish',
            'post_title'   => $title,
            'post_name'    => $slugs[$item['id']] ?? sanitize_title($title),
            'post_date'    => $item['date'] . ' 09:00:00',
            'post_content' => '',
            'post_author'  => 1,
        ];
        $post_id = $post_id ? wp_update_post(wp_slash($postarr), true) : wp_insert_post(wp_slash($postarr), true);
        if (is_wp_error($post_id)) {
            WP_CLI::warning("$title : " . $post_id->get_error_message());
            continue;
        }
        update_post_meta($post_id, '_quatro_old_news', $item['id']);

        // Corps : les textes qui suivent le titre, puis les images dans leur ordre d'origine.
        $blocks = array_map('quatro_import_paragraph', $texts);
        $cover = 0;
        foreach ($item['blocks'] as $block) {
            if ($block['type'] !== 'images') {
                continue;
            }
            $ids = [];
            foreach ($block['images'] as $url) {
                $file = rawurldecode(basename(parse_url($url, PHP_URL_PATH)));
                $id = quatro_import_photo("$dir/photos/news/$file", "news/$file", 'news-' . pathinfo($file, PATHINFO_FILENAME), $post_id, $title);
                if (!$id) {
                    continue;
                }
                if (!$cover) {
                    $cover = $id; // La première image devient l'image à la une.
                    continue;
                }
                $ids[] = $id;
            }
            if (count($ids) === 1) {
                $blocks[] = quatro_import_image_block($ids[0]);
            } elseif ($ids) {
                $blocks[] = quatro_import_gallery_block($ids, true);
            }
        }
        if ($cover) {
            set_post_thumbnail($post_id, $cover);
        } else {
            delete_post_thumbnail($post_id);
        }
        wp_update_post(wp_slash(['ID' => $post_id, 'post_content' => implode("\n\n", $blocks)]));

        WP_CLI::log(sprintf('[%d/%d] %s — %s', $index + 1, $total, $item['date'], $title));
    }
}

/* ---------------------------------------------------------------- Lancement */

if ($do_projects) {
    $projects = json_decode(file_get_contents("$dir/projets.json"), true);
    quatro_import_projects(array_slice($projects, $from, $to ? $to - $from : null, true), $dir, $limit);
}
if ($do_news && is_file("$dir/news.json")) {
    $news = json_decode(file_get_contents("$dir/news.json"), true);
    quatro_import_news(array_slice($news, $from, $to ? $to - $from : null, true), $dir, $limit);
}

wp_defer_term_counting(false);
WP_CLI::success('Import terminé.');
