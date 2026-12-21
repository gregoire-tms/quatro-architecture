<?php
/**
 * Redirections des adresses de l’ancien site (KiwiBO) vers le nouveau.
 *
 * Le jour où le nouveau site prendra le domaine quatroarchitecture.fr, les liens
 * existants (Google, partenaires, réseaux sociaux, fiches PDF) mèneront à la bonne
 * page au lieu d’une erreur 404. Seules les adresses introuvables sont concernées.
 *
 * @package Quatro_Core
 */

defined('ABSPATH') || exit;

const QUATRO_OLD_SITE_URL = 'https://www.quatroarchitecture.fr/';

/** Rubriques de l’ancien site → typologie ou spécialité du nouveau. */
function quatro_old_site_categories(): array
{
    return [
        'bureaux'                                      => ['typologie', 'bureaux'],
        'centre-de-loisirs'                            => ['typologie', 'centre-de-loisirs'],
        'college-lycee'                                => ['typologie', 'college-et-lycee'],
        'collectivites'                                => ['typologie', 'equipements'],
        'hotels'                                       => ['typologie', 'hotels'],
        'batiments-industriels'                        => ['typologie', 'industrie-et-commerce'],
        'logements-collectifs'                         => ['typologie', 'logements'],
        'petite-enfance'                               => ['typologie', 'petite-enfance'],
        'restaurant-scolaire'                          => ['typologie', 'scolaire'],
        'activites-maedicales-maisons-de-sante'        => ['typologie', 'sante'],
        'ecoles-colleges-lycees-restaurants-scolaires' => ['typologie', 'scolaire'],
        'social'                                       => ['typologie', 'social-et-associatif'],
        'sports-stades'                                => ['typologie', 'sports'],
        'urbain'                                       => ['typologie', 'urbain'],
        'eco-construction'                             => ['specialite', 'ecoconstruction'],
        'bim'                                          => ['specialite', 'bim'],
        'patrimoine'                                   => ['specialite', 'patrimoine'],
        'conception-participative'                     => ['specialite', 'conception-participative'],
    ];
}

/** Adresse du nouveau site correspondant à un chemin de l’ancien, ou chaîne vide. */
function quatro_old_site_destination(string $path): string
{
    $path = trim($path, '/');
    $projects = (string) get_post_type_archive_link('realisation');

    // Fiche projet : /realisation/<slug>/
    if (preg_match('~^realisation/([^/]+)$~', $path, $m)) {
        $ids = get_posts([
            'post_type'      => 'realisation',
            'post_status'    => 'publish',
            'fields'         => 'ids',
            'posts_per_page' => 1,
            'meta_key'       => '_quatro_old_url',
            'meta_value'     => QUATRO_OLD_SITE_URL . 'realisation/' . $m[1] . '/',
        ]);
        return $ids ? (string) get_permalink($ids[0]) : $projects;
    }

    // Rubrique : /realisations/<rubrique>/
    if (preg_match('~^realisations(?:/([^/]+))?$~', $path, $m)) {
        $category = quatro_old_site_categories()[$m[1] ?? ''] ?? null;
        if ($category) {
            $link = get_term_link($category[1], $category[0]);
            if (!is_wp_error($link)) {
                return $link;
            }
        }
        return $projects;
    }

    // Photos : originaux et vignettes de l’ancien site.
    if (preg_match('~^content/(?:cache/)?diaporama_photo/(?:\d+x\d+/)?([^/]+)$~', $path, $m)) {
        return quatro_old_site_photo_url($m[1]);
    }
    if (preg_match('~^content/filemanager/([^/]+)$~', $path, $m)) {
        return quatro_old_site_photo_url('news/' . rawurldecode($m[1]));
    }

    $pages = [
        'pages/news'                        => home_url('/'),
        'pages/accueil'                     => home_url('/'),
        'pages/lagence'                     => 'agence',
        'pages/historique'                  => 'agence',
        'pages/equipe-quatro-architecture'  => 'agence',
        'pages/mentions-legales'            => 'mentions-legales',
        'pages/contact'                     => 'contact',
        'pages/coordonnees'                 => 'contact',
        'pages/confirmation-de-contact'     => 'contact',
        'contact.php'                       => 'contact',
    ];
    if (isset($pages[$path])) {
        $target = $pages[$path];
        if (str_starts_with($target, 'http')) {
            return $target;
        }
        $page = get_page_by_path($target);
        return $page ? (string) get_permalink($page) : home_url('/');
    }

    return '';
}

function quatro_old_site_photo_url(string $key): string
{
    $ids = get_posts([
        'post_type'      => 'attachment',
        'post_status'    => 'inherit',
        'fields'         => 'ids',
        'posts_per_page' => 1,
        'meta_key'       => '_quatro_old_photo',
        'meta_value'     => $key,
    ]);
    return $ids ? (string) wp_get_attachment_url($ids[0]) : '';
}

function quatro_redirect_old_site_urls(): void
{
    if (!is_404() || !in_array($_SERVER['REQUEST_METHOD'] ?? '', ['GET', 'HEAD'], true)) {
        return;
    }

    $path = rawurldecode((string) wp_parse_url($_SERVER['REQUEST_URI'] ?? '', PHP_URL_PATH));
    $home_path = (string) wp_parse_url(home_url('/'), PHP_URL_PATH);
    if ($home_path !== '/' && str_starts_with($path, $home_path)) {
        $path = substr($path, strlen($home_path));
    }

    $destination = quatro_old_site_destination($path);
    if ($destination !== '') {
        wp_safe_redirect($destination, 301, 'QuAtro – ancien site');
        exit;
    }
}
add_action('template_redirect', 'quatro_redirect_old_site_urls', 1);
