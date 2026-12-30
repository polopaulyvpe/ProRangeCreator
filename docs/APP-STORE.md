# Publier ProRange Creator sur l'App Store

Ce qui est déjà fait dans le code : manifeste de confidentialité (`App/PrivacyInfo.xcprivacy`), clés de l'Info.plist
(catégorie Graphisme et design, pas de chiffrement à déclarer, message pour enregistrer dans Photos), écran
« Licences et confidentialité » (Actions › Aide) avec la licence MIT de ProCraft, version 1.0.0, icône 1024 sans
transparence, job de publication `.github/workflows/release.yml`. Aucune fonction n'a été retirée.

Ce qui reste est de ton côté : un compte payant, des réglages dans App Store Connect et des secrets GitHub.
Rien de tout ça ne passe par moi (identifiants, clés, paiement).

## 1. Compte développeur

1. S'inscrire à l'**Apple Developer Program** (99 € par an) : <https://developer.apple.com/programs/>. Un Apple ID
   gratuit ne permet pas de publier.
2. Relever ton **Team ID** (10 caractères) : <https://developer.apple.com/account> › Membership details.

## 2. Fiche de l'app dans App Store Connect

1. <https://appstoreconnect.apple.com> › Apps › « + » › Nouvelle app.
   - Plateforme iOS, nom « ProRange Creator » (s'il est pris, un autre nom ; le nom affiché sous l'icône ne change pas).
   - Langue principale : français.
   - Identifiant de lot : `com.paulpenal.prorangecreator` (le créer d'abord dans Certificates, Identifiers & Profiles ›
     Identifiers si la liste est vide).
   - SKU : `prorangecreator`.
2. **Confidentialité de l'app** : « Données non collectées ».
3. **URL de la politique de confidentialité** : la page `docs/privacy/index.html` du dépôt, publiée (voir 4).
4. **Classification par âge** : questionnaire tout à « Non » → 4+.
5. **Prix** : gratuit ou payant, à ton choix ; pour une app payante, signer d'abord l'accord « Paid Apps » et remplir
   les informations bancaires et fiscales (Agreements, Tax, and Banking).
6. **Captures d'écran** : iPad 13 pouces (2064 × 2752 ou 2752 × 2064), au moins une ; à faire sur l'iPad ou au
   simulateur. Montrer tes propres peintures.
7. **Description** et mots-clés : ne pas citer d'autres apps (Procreate…) dans le nom, le sous-titre ou les mots-clés ;
   dire « importe les pinceaux .brush, .abr, .kpp… » dans la description est permis.

## 3. Clé d'API pour l'envoi automatique

1. App Store Connect › Utilisateurs et accès › Intégrations › API App Store Connect › « + ».
   Rôle **Admin** (nécessaire pour que la signature automatique crée certificat et profil).
2. Télécharger `AuthKey_XXXXXXXXXX.p8` (une seule fois possible), noter **Key ID** et **Issuer ID**.
3. Dans GitHub : dépôt › Settings › Secrets and variables › Actions › New repository secret :
   - `APPLE_TEAM_ID` : le Team ID ;
   - `ASC_KEY_ID` : le Key ID ;
   - `ASC_ISSUER_ID` : l'Issuer ID ;
   - `ASC_KEY_P8_BASE64` : le contenu du `.p8` en base64. Sous Windows (PowerShell) :
     `[Convert]::ToBase64String([IO.File]::ReadAllBytes("C:\chemin\AuthKey_XXXXXXXXXX.p8")) | Set-Clipboard`
     puis coller.

## 4. Publier la politique de confidentialité

Remplacer `[adresse de contact]` dans `docs/privacy/index.html` par une adresse où l'on peut te joindre (une adresse
dédiée si tu ne veux pas montrer la tienne). Puis activer **GitHub Pages** : dépôt › Settings › Pages › Source
« Deploy from a branch », branche `main`, dossier `/docs`. L'adresse sera
`https://polopaulyvpe.github.io/ProRangeCreator/privacy/`.

## 5. Envoyer un build

GitHub › Actions › « Publication App Store » › Run workflow. Le job archive l'app signée et l'envoie sur App Store
Connect (numéro de build = numéro du lancement). Le build apparaît dans TestFlight après le traitement d'Apple
(10 à 30 minutes). Tester sur l'iPad par TestFlight avant de soumettre.

## 6. Soumettre à la vérification

Dans la fiche de la version : choisir le build, remplir « Notes pour l'équipe de vérification », par exemple :

> App de peinture de panoramas 360° pour iPad, au Pencil ou au doigt. Aucun compte, aucune connexion. Pour tester :
> créer une toile depuis la galerie, peindre, toucher « Déplier » en haut pour voir tout le panorama, « Importer et exporter » pour
> exporter. La caméra ne sert qu'à « Scanner autour de soi » (galerie ou toile), qui assemble un panorama sur l'appareil. Un modèle Core ML embarqué y estime la profondeur des photos, hors connexion ; il ne crée aucune image. Les pinceaux importables (.brush, .abr, .kpp…) ne sont lus que si l'utilisateur les choisit.

Puis « Ajouter pour vérification ».

## Points à surveiller à la vérification

- **Ressemblance avec Procreate** (règle 4.1, imitations) : l'interface de la toile est propre à l'app
  depuis le 2026-12-11, les couleurs, les calques, la galerie, les pinceaux et leurs réglages, la sélection et la transformation depuis
  le 2026-12-12 (voir DECISIONS.md). Le risque est réduit, pas nul : un avis juridique reste utile, et le nom de l'app est à
  décider. Si Apple reproche encore une ressemblance, modifier l'apparence (couleurs, disposition), pas retirer des fonctions.
- **Pinceaux livrés** : tous écrits pour l'app et calculés par elle ; aucun fichier, nom ni image d'une autre app.
- **Mentions de Procreate, Photoshop, GIMP, Krita** : seulement pour dire quels fichiers l'app sait lire, avec la
  mention que ce sont des marques de leurs propriétaires (écran Licences).
