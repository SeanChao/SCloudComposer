set -e

# Create a crontab job to update the certificate
# Certificate is updated monthly, using the cert.sh in the same directory
echo "Create a crontab job to update the certificate"
CRON_FILE=/etc/cron.d/cert_update
# Read the domains from yaml config. The camouflage site, when configured, gets
# its own certificate in its own directory and a Caddy restart after renewal.
DOMAIN=$(yq '.domain' config.yaml)
SITE_HOST=$(yq '.site.host // ""' config.yaml)
SITE_CERT_DIR=$(yq '.site.cert_dir // "./cert-site"' config.yaml)

CRON_CMD="/bin/bash $(pwd)/cert.sh ${DOMAIN} > cron_cert.log && docker-compose restart xray"
if [ -n "$SITE_HOST" ]; then
    CRON_CMD="$CRON_CMD && /bin/bash $(pwd)/cert.sh ${SITE_HOST} '' ${SITE_CERT_DIR} >> cron_cert.log && docker-compose restart caddy"
fi
echo "* * 1 * * root cd $(pwd) && ${CRON_CMD}" | sudo tee ${CRON_FILE}
sudo systemctl status --no-pager cron | grep -q "Active: active" && echo "Cron is active" || echo "Cron is not active"
