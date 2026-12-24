To apply this configuration
```
ansible-playbook -k -K -i inventory.ini playbook.yaml
```

The lowercase `-k` may be dropped if the inventory is all setup to accept ssh keys.

Other useful flags for testing are
| | |
| --- | --- |
| `-C` | check |
| `-D` | diff |
| `-l <host>` | limit to the given \<host> |