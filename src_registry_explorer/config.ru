require_relative 'config'
require 'stack-service-base'
require_relative 'sinatra/sinatra_server'

StackServiceBase.rack_setup(self)
use RegistryExplorer::RequestContext
run RegistryExplorerFront
