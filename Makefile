.PHONY: all clean status run test help vm vm-ssh vm-stop vm-status vm-destroy

all:
	@bash misc/cluster.sh up

clean:
	@bash misc/cluster.sh down

status:
	@bash misc/cluster.sh status

run:
	@bash misc/cluster.sh run

test:
	@bash misc/cluster.sh test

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
