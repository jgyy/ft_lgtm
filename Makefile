.PHONY: all clean status urls run test tunnel tunnel-status tunnel-down help vm vm-ssh vm-stop vm-status vm-destroy

all:
	@bash misc/cluster.sh up
	@bash misc/tunnel.sh up optional

clean:
	@bash misc/cluster.sh down; cluster=$$?; bash misc/tunnel.sh down && exit $$cluster

status:
	@bash misc/cluster.sh status

urls:
	@bash misc/cluster.sh urls

run:
	@bash misc/cluster.sh run

test:
	@bash misc/cluster.sh test

tunnel:
	@bash misc/tunnel.sh up

tunnel-status:
	@bash misc/tunnel.sh status

tunnel-down:
	@bash misc/tunnel.sh down

help:
	@bash misc/vm.sh help

vm:
	@bash misc/vm.sh start

vm-ssh:
	@bash misc/vm.sh ssh

vm-stop :
	@bash misc/vm.sh stop

vm-status:
	@bash misc/vm.sh status

vm-destroy:
	@bash misc/vm.sh destroy
