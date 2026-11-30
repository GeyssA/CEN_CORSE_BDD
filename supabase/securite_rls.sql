-- =============================================================================
-- VERROUILLAGE DE LA BASE CEN CORSE
-- À coller TEL QUEL dans Supabase → SQL Editor → New query → Run.
-- Rien à modifier dans ce fichier.
-- =============================================================================
--
-- POURQUOI ?
--   Aujourd'hui, n'importe qui peut télécharger toutes les observations avec la
--   clé publique de la page, sans connaître le code. Après ce script, seule une
--   personne connectée avec le code d'équipe peut lire les données, et personne
--   ne peut les modifier depuis Internet (les imports via le dashboard restent possibles).
--
-- AVANT DE LANCER CE SCRIPT (une seule fois, 2 minutes) :
--   1. Authentication → Sign In / Providers → Email :
--        désactiver « Allow new users to sign up ».
--   2. Authentication → Users → Add user → Create new user :
--        Email    : bdd-equipe@cen-corse.org     (identifiant technique, jamais affiché)
--        Password : le CODE D'ÉQUIPE choisi       (6 caractères minimum, 12+ conseillés)
--        Cocher « Auto Confirm User ».
--   Si ce compte n'existe pas encore, le script s'arrête sans rien modifier.
--
-- CHANGER LE CODE D'ÉQUIPE PLUS TARD (départ d'un collègue…) :
--   coller ces 2 lignes dans le SQL Editor, remplacer NOUVEAU-CODE, Run :
--     update auth.users set encrypted_password = extensions.crypt('NOUVEAU-CODE', extensions.gen_salt('bf')), updated_at = now() where email = 'bdd-equipe@cen-corse.org';
--     delete from auth.sessions where user_id = (select id from auth.users where email = 'bdd-equipe@cen-corse.org');
--   (la 2e ligne déconnecte tout le monde ; chacun se reconnecte avec le nouveau code)
-- =============================================================================

begin;

-- -----------------------------------------------------------------------------
-- 1. Le compte d'équipe doit exister (sinon on arrête tout, sans rien modifier)
-- -----------------------------------------------------------------------------
do $$
begin
    if not exists (select 1 from auth.users where lower(email) = 'bdd-equipe@cen-corse.org') then
        raise exception 'Le compte bdd-equipe@cen-corse.org n''existe pas encore. Créez-le d''abord : Authentication > Users > Add user (voir en tête du script). Rien n''a été modifié.';
    end if;
end $$;

-- -----------------------------------------------------------------------------
-- 2. Liste des comptes autorisés à lire (ici : le seul compte d'équipe).
--    Protège même si les inscriptions étaient réactivées par erreur un jour.
-- -----------------------------------------------------------------------------
create table if not exists public.membres_autorises (
    email     text primary key,
    nom       text,
    ajoute_le timestamptz not null default now()
);
comment on table public.membres_autorises is
    'Comptes autorisés à lire la BDD CEN Corse. Gérée depuis le dashboard uniquement.';
alter table public.membres_autorises enable row level security;   -- aucune politique : invisible depuis l'API
revoke all on public.membres_autorises from anon, authenticated;

insert into public.membres_autorises (email, nom)
values ('bdd-equipe@cen-corse.org', 'Compte équipe BDD')
on conflict (email) do nothing;

create or replace function public.est_membre_cen()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1
          from public.membres_autorises m
         where lower(m.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
    );
$$;
revoke all on function public.est_membre_cen() from public, anon;
grant execute on function public.est_membre_cen() to authenticated;

-- -----------------------------------------------------------------------------
-- 3. Verrouillage des tables lues par l'appli
--    RLS activée, anciennes règles supprimées (dont d'éventuelles lectures publiques),
--    plus aucun droit pour les visiteurs anonymes, lecture seule pour le compte d'équipe.
-- -----------------------------------------------------------------------------
do $$
declare
    t text;
    p record;
begin
    foreach t in array array['CENCORSE_BDD', 'taxon_ref', 'vernacularname'] loop
        if to_regclass(format('public.%I', t)) is null then
            raise notice 'Table public.% absente : ignorée', t;
            continue;
        end if;

        execute format('alter table public.%I enable row level security', t);

        for p in select policyname from pg_policies
                  where schemaname = 'public' and tablename = t loop
            execute format('drop policy %I on public.%I', p.policyname, t);
        end loop;

        execute format('revoke all on public.%I from anon', t);
        execute format('revoke all on public.%I from authenticated', t);
        execute format('grant select on public.%I to authenticated', t);
        execute format('create policy "Lecture réservée aux membres CEN" on public.%I for select to authenticated using ((select public.est_membre_cen()))', t);

        raise notice 'Table public.% verrouillée', t;
    end loop;
end $$;

-- -----------------------------------------------------------------------------
-- 4. La « vue lisible » cen_corse_lisible
--    Une vue Postgres contourne par défaut les règles de ses tables :
--    security_invoker = true lui fait appliquer les droits de la personne connectée.
-- -----------------------------------------------------------------------------
do $$
declare
    k "char";
    p record;
begin
    select c.relkind into k
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relname = 'cen_corse_lisible';

    if k is null then
        raise notice 'cen_corse_lisible absente : ignorée';

    elsif k = 'v' then
        execute 'alter view public.cen_corse_lisible set (security_invoker = true)';
        execute 'revoke all on public.cen_corse_lisible from anon, authenticated';
        execute 'grant select on public.cen_corse_lisible to authenticated';
        raise notice 'Vue cen_corse_lisible : security_invoker activé';

    elsif k = 'r' then
        execute 'alter table public.cen_corse_lisible enable row level security';
        for p in select policyname from pg_policies
                  where schemaname = 'public' and tablename = 'cen_corse_lisible' loop
            execute format('drop policy %I on public.cen_corse_lisible', p.policyname);
        end loop;
        execute 'revoke all on public.cen_corse_lisible from anon, authenticated';
        execute 'grant select on public.cen_corse_lisible to authenticated';
        execute 'create policy "Lecture réservée aux membres CEN" on public.cen_corse_lisible for select to authenticated using ((select public.est_membre_cen()))';
        raise notice 'Table cen_corse_lisible verrouillée';

    elsif k = 'm' then
        execute 'revoke all on public.cen_corse_lisible from anon, authenticated';
        execute 'grant select on public.cen_corse_lisible to authenticated';
        raise warning 'cen_corse_lisible est une vue MATERIALISEE : lisible par tout compte connecte. Les inscriptions doivent rester desactivees.';
    end if;
end $$;

commit;


-- =============================================================================
-- VÉRIFICATION (facultatif) — à lancer après, bloc par bloc
-- =============================================================================

-- a) Visiteur sans code → attendu : ERROR « permission denied for table CENCORSE_BDD »
-- begin; set local role anon;
-- select count(*) from public."CENCORSE_BDD";
-- rollback;

-- b) Compte d'équipe → attendu : le nombre total d'observations (10 288 au 30/11/2026)
-- begin; set local role authenticated;
-- select set_config('request.jwt.claims', '{"role":"authenticated","email":"bdd-equipe@cen-corse.org"}', true);
-- select (select count(*) from public."CENCORSE_BDD") as observations,
--        (select count(*) from public.cen_corse_lisible) as vue_lisible;
-- rollback;

-- c) Database → Advisors → Security Advisor : toute AUTRE table du schéma public
--    sans RLS reste lisible avec la clé publique.


-- =============================================================================
-- FACULTATIF — accélérer le référentiel taxon_ref (≈ 690 000 lignes TAXREF)
-- L'appli n'y lit que les taxons cités dans les observations ; ces index rendent
-- ces recherches instantanées. Sans danger, à lancer une fois quand vous voulez.
-- =============================================================================
-- create index if not exists taxon_ref_scientificnameid_idx    on public.taxon_ref (scientificnameid);
-- create index if not exists taxon_ref_acceptednameusageid_idx on public.taxon_ref (acceptednameusageid);
