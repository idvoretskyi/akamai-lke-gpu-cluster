# Optional Object Storage mirror

The default model downloads directly from Hugging Face; no bucket or S3 keys
are needed. A private Object Storage mirror is optional. Create its bucket and
keys outside OpenTofu, so destroying the cluster does not delete the weights.
Choose a globally unique bucket name and create separate upload and read-only
keys:

```bash
curl -X POST https://api.linode.com/v4/object-storage/buckets \
  -H "Authorization: Bearer $LINODE_TOKEN" -H "Content-Type: application/json" \
  -d '{"label":"my-lke-model-weights-a1b2c3","region":"de-fra-2","acl":"private"}'
linode-cli object-storage keys-create --label weights-rw \
  --bucket_access.bucket_name my-lke-model-weights-a1b2c3 --bucket_access.region de-fra-2 \
  --bucket_access.permissions read_write
linode-cli object-storage keys-create --label weights-ro \
  --bucket_access.bucket_name my-lke-model-weights-a1b2c3 --bucket_access.region de-fra-2 \
  --bucket_access.permissions read_only
```

Upload the weights and `dflash-` drafter from
`unsloth/Muse-Glimmer-1.5-30B-GGUF` under a prefix such as
`Muse-Glimmer-1.5-30B-GGUF/`. For Frankfurt the S3 endpoint is
`https://de-fra-1.linodeobjects.com`; with boto3 set
`request_checksum_calculation="when_required"`. The endpoint in
`tofu/locals.tf` is specific to that Object Storage cluster.

Set `model_s3_access_key` and `model_s3_secret_key` in `tofu.auto.tfvars` to
the read-only key and apply. OpenTofu creates the `vllm/model-s3` Secret. Then
in `gitops/vllm/inferenceservice.yaml`:

- Set `spec.predictor.serviceAccountName` to `model`.
- Set `spec.predictor.model.storageUri` to
  `s3://my-lke-model-weights-a1b2c3/Muse-Glimmer-1.5-30B-GGUF`.
- Replace `-hf ...` with `-m` and the GGUF filename under `/mnt/models`, for
  example `/mnt/models/Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf`, and add
  `--spec-draft-model` with the drafter's path.

KServe strips the storage URI prefix when downloading into `/mnt/models`.
Commit and push the workload change. The bucket remains after `tofu destroy`
and may still incur charges.
