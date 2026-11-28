
#!/bin/bash

set -Eeuo pipefail

# ==================================================
# Configuration
# ==================================================

NETWORK_NAME="videotheque-network"
CONTAINER_NAME="mongodb"
VOLUME_NAME="mongodb-data"
CONFIG_VOLUME_NAME="79333dd44d71d98eb0fd6c56d818e083b1cded660de8b0f6eb3fa8b5f1a6fca7"

IMAGE_NAME="mongo:8"
DATABASE_NAME="videotheque"

# MongoDB n'est pas exposé sur l'hôte.
# Il est accessible depuis les conteneurs du réseau Docker.
MONGO_PORT="27017"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"

# ==================================================
# Fonctions
# ==================================================

read_env_value() {
    local key="$1"
    sed -n "s/^${key}=//p" "$ENV_FILE" | head -n 1 | tr -d '\r'
}


write_env_file() {
    umask 077

    local JWT_SECRET_KEY

    JWT_SECRET_KEY="$(
        "$SCRIPT_DIR/.venv/bin/python" -c \
        "import secrets; print(secrets.token_urlsafe(64))"
    )"

    cat > "$ENV_FILE" <<EOF
MONGO_USERNAME=$MONGO_USER
MONGO_PASSWORD=$MONGO_PASSWORD
MONGO_HOST=mongodb
MONGO_PORT=$MONGO_PORT
MONGO_DATABASE=$DATABASE_NAME
MONGO_AUTH_SOURCE=admin
JWT_SECRET_KEY=$JWT_SECRET_KEY
EOF

    chmod 600 "$ENV_FILE"
}


bootstrap_admin() {
    echo
    echo "Initialisation du compte administrateur..."

    if [[ ! -f "$SCRIPT_DIR/bootstrap_admin.py" ]]; then
        echo "Erreur : bootstrap_admin.py introuvable."
        return 1
    fi

    if [[ ! -x "$SCRIPT_DIR/.venv/bin/python" ]]; then
        echo "Erreur : environnement Python introuvable."
        return 1
    fi

    "$SCRIPT_DIR/.venv/bin/python" \
        "$SCRIPT_DIR/bootstrap_admin.py"
}


wait_for_mongodb() {
    echo "Attente du démarrage de MongoDB..."

    local mongoReady=false

    for i in {1..30}; do
        if docker exec "$CONTAINER_NAME" mongosh --quiet \
            --username "$MONGO_USER" \
            --password "$MONGO_PASSWORD" \
            --authenticationDatabase "$MONGO_AUTH_SOURCE" \
            --eval 'db.adminCommand({ ping: 1 }).ok' \
            2>/dev/null | grep -q 1; then

            mongoReady=true
            echo "MongoDB est prêt et l'authentification fonctionne."
            break
        fi

        sleep 2
    done

    if [[ "$mongoReady" == false ]]; then
        echo "Erreur : MongoDB n'est pas prêt ou l'authentification a échoué."
        docker logs "$CONTAINER_NAME" --tail 50
        return 1
    fi
}


start_mongodb() {
    echo "Démarrage de MongoDB..."

    docker run -d \
        --name "$CONTAINER_NAME" \
        --network "$NETWORK_NAME" \
        --restart unless-stopped \
        -v "$VOLUME_NAME:/data/db" \
        -v "$CONFIG_VOLUME_NAME:/data/configdb" \
        "$IMAGE_NAME"
}


# ==================================================
# Vérification de Docker
# ==================================================

echo "Vérification de Docker..."

if ! command -v docker >/dev/null 2>&1; then
    echo "Erreur : Docker n'est pas installé."
    exit 1
fi

if ! docker info >/dev/null 2>&1; then
    echo "Erreur : Docker n'est pas accessible."
    exit 1
fi

# ==================================================
# Vérification de l'environnement Python
# ==================================================

if [[ ! -x "$SCRIPT_DIR/.venv/bin/python" ]]; then
    echo "Erreur : environnement Python introuvable."
    echo "Crée-le avec : python3 -m venv .venv"
    exit 1
fi

# ==================================================
# Création du réseau
# ==================================================

echo "Vérification du réseau Docker..."

if ! docker network inspect "$NETWORK_NAME" >/dev/null 2>&1; then
    docker network create "$NETWORK_NAME"
    echo "Réseau créé."
else
    echo "Réseau existant."
fi

# ==================================================
# Vérification des volumes
# ==================================================

echo "Vérification du volume MongoDB..."

if ! docker volume inspect "$VOLUME_NAME" >/dev/null 2>&1; then
    echo "Erreur : le volume de données $VOLUME_NAME est introuvable."
    echo "Arrêt pour éviter de créer une base vide."
    exit 1
fi

echo "Volume de données existant."

if ! docker volume inspect "$CONFIG_VOLUME_NAME" >/dev/null 2>&1; then
    echo "Erreur : le volume de configuration est introuvable."
    echo "Arrêt pour éviter de perdre la configuration existante."
    exit 1
fi

echo "Volume de configuration existant."

# ==================================================
# Gestion des identifiants
# ==================================================

echo "Récupération des identifiants existants..."

if [[ ! -f "$ENV_FILE" ]]; then
    echo "Erreur : aucun fichier .env disponible."
    exit 1
fi

MONGO_USER="$(read_env_value MONGO_USERNAME)"
MONGO_PASSWORD="$(read_env_value MONGO_PASSWORD)"
MONGO_AUTH_SOURCE="$(read_env_value MONGO_AUTH_SOURCE)"

MONGO_AUTH_SOURCE="${MONGO_AUTH_SOURCE:-admin}"

if [[ -z "$MONGO_USER" || -z "$MONGO_PASSWORD" ]]; then
    echo "Erreur : identifiants MongoDB manquants."
    exit 1
fi

if [[ "$MONGO_AUTH_SOURCE" != "admin" ]]; then
    echo "Erreur : MONGO_AUTH_SOURCE doit être admin."
    exit 1
fi

# ==================================================
# Gestion de l'ancien conteneur
# ==================================================

CONTAINER_EXISTS=false

if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    CONTAINER_EXISTS=true
    echo "Un conteneur MongoDB existe déjà."

    read -r -p "Souhaites-tu le recréer ? (o/N) : " RESPONSE

    if [[ "$RESPONSE" == "o" || "$RESPONSE" == "O" ]]; then
        docker rm -f "$CONTAINER_NAME"
        CONTAINER_EXISTS=false
    else
        echo "Conservation du conteneur existant."
    fi
fi

# ==================================================
# Démarrage éventuel de MongoDB
# ==================================================

if [[ "$CONTAINER_EXISTS" == false ]]; then
    start_mongodb
else
    if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME")" != "true" ]]; then
        echo "Redémarrage du conteneur existant..."
        docker start "$CONTAINER_NAME"
    fi
fi

# ==================================================
# Attente de MongoDB
# ==================================================

wait_for_mongodb

# ==================================================
# Création de la base et de la collection
# ==================================================

echo "Initialisation de la base de données..."

docker exec "$CONTAINER_NAME" mongosh \
    --quiet \
    --username "$MONGO_USER" \
    --password "$MONGO_PASSWORD" \
    --authenticationDatabase "$MONGO_AUTH_SOURCE" \
    --eval "
        const database = db.getSiblingDB('$DATABASE_NAME');

        if (!database.getCollectionNames().includes('films')) {
            database.createCollection('films');
            print('Collection films créée.');
        } else {
            print('Collection films déjà existante.');
        }
    "

# ==================================================
# Initialisation facultative du compte administrateur
# ==================================================

echo
read -r -p "Souhaites-tu lancer le bootstrap administrateur ? (o/N) : " RESPONSE

if [[ "$RESPONSE" == "o" || "$RESPONSE" == "O" ]]; then
    bootstrap_admin
fi

# ==================================================
# Fin
# ==================================================

echo
echo "=========================================="
echo "Installation MongoDB terminée !"
echo "=========================================="
echo "Conteneur          : $CONTAINER_NAME"
echo "Réseau             : $NETWORK_NAME"
echo "Volume données     : $VOLUME_NAME"
echo "Volume configuration : $CONFIG_VOLUME_NAME"
echo "Base               : $DATABASE_NAME"
echo "Collection         : films"
echo "Port publié        : aucun"
echo "Accès Docker       : mongodb:27017"
echo "=========================================="
