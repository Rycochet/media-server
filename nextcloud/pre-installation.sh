#!/bin/sh

# Runs before Nextcloud's first install (mounted into /docker-entrypoint-hooks.d/pre-installation/).
#
# Nextcloud 34 connects to its own database before it creates it, so the install fails with
# 'database "nextcloud" does not exist'. Creating the empty database first lets the rest of its
# setup carry on as normal (it still makes its own oc_admin user and gives it the rights it needs).
#
# The image has no psql, so this uses PHP's PDO. The entrypoint has already read the _FILE secrets
# into POSTGRES_PASSWORD and friends.

exec php -r '
$name = getenv("POSTGRES_DB");
try {
    $db = new PDO("pgsql:host=" . getenv("POSTGRES_HOST") . ";dbname=postgres",
        getenv("POSTGRES_USER"), getenv("POSTGRES_PASSWORD"),
        [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
    $query = $db->prepare("SELECT 1 FROM pg_database WHERE datname = ?");
    $query->execute([$name]);
    if ($query->fetchColumn()) {
        echo "Database \"$name\" already exists\n";
    } else {
        $db->exec("CREATE DATABASE \"" . str_replace("\"", "\"\"", $name) . "\"");
        echo "Created database \"$name\"\n";
    }
} catch (Exception $e) {
    fwrite(STDERR, "Could not create database \"$name\": " . $e->getMessage() . "\n");
    exit(1);
}
'
