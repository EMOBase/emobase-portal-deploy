# Single entry point for emobase-portal-deploy's SequenceServer extensions.
# SequenceServer's :require config accepts one file, so load every extension
# from here and start the server with `-r /opt/emobase.rb`.
require '/opt/links_jbrowse2'
require '/opt/version_filter'
require '/opt/databases'
