#!/usr/bin/env python3
"""Run the security-enable Lambda from the template against a fake AWS.

Usage: security_enable_lambda_test.py <template.yaml>
Prints one line per check that passed; exits 1 with the reason on the first failure.
"""
import sys
import types

import yaml

ACCOUNT = '123456789012'
BUCKET = f'config-bucket-{ACCOUNT}-us-east-1'
SLR = f'arn:aws:iam::{ACCOUNT}:role/aws-service-role/config.amazonaws.com/AWSServiceRoleForConfig'


class Loader(yaml.SafeLoader):
    pass


Loader.add_multi_constructor(
    '!',
    lambda loader, tag, node: loader.construct_scalar(node)
    if isinstance(node, yaml.ScalarNode)
    else loader.construct_sequence(node)
    if isinstance(node, yaml.SequenceNode)
    else loader.construct_mapping(node),
)
doc = yaml.load(open(sys.argv[1]), Loader=Loader)
resources = doc['Resources']


def check(description, condition):
    if not condition:
        print(f'FAILED: {description}')
        sys.exit(1)
    print(description)


# ── the Lambda's role ──
statements = resources['SecurityEnablementRole']['Properties']['Policies'][0]['PolicyDocument']['Statement']


def actions(statement):
    value = statement['Action']
    return value if isinstance(value, list) else [value]


pass_role = [s for s in statements if 'iam:PassRole' in actions(s)]
check('role: one statement passes a role', len(pass_role) == 1 and actions(pass_role[0]) == ['iam:PassRole'])
check('role: it passes only the Config service-linked role',
      pass_role[0]['Resource'].endswith(':role/aws-service-role/config.amazonaws.com/AWSServiceRoleForConfig')
      and '*' not in pass_role[0]['Resource'])
check('role: it passes it only to AWS Config',
      pass_role[0]['Condition'] == {'StringEquals': {'iam:PassedToService': 'config.amazonaws.com'}})
s3_statements = [s for s in statements if any(a.startswith('s3:') for a in actions(s))]
check('role: S3 rights are only on the Config bucket',
      s3_statements and all(
          s['Resource'].endswith(':s3:::config-bucket-${AWS::AccountId}-us-east-1') for s in s3_statements))
every = [a for s in statements for a in actions(s)]
check('role: it can read the recorder status', 'config:DescribeConfigurationRecorderStatus' in every)
check('role: it cannot delete or stop anything',
      not any(word in a for a in every for word in ('Delete', 'Stop', 'Disable')))
check('stack: the result is an output',
      doc['Outputs']['SecurityServicesResult']['Condition'] == 'RunSecurityServices'
      and 'SecurityEnablementCustomResource.Results' in repr(doc['Outputs']['SecurityServicesResult']['Value']))


# ── a fake AWS ──
class ClientError(Exception):
    def __init__(self, code, message=''):
        super().__init__(f'An error occurred ({code}): {message}')
        self.response = {'Error': {'Code': code, 'Message': message}}


class NoSuchEntity(ClientError):
    pass


class Aws:
    """The account's state, and every call that changed it."""

    def __init__(self, recorders=(), recording=True, last_status='SUCCESS', channels=(),
                 bucket=None, role=False, deny_pass_role=False, role_delay=0, deny_delivery=False):
        self.recorders = list(recorders)
        self.recording = recording
        self.last_status = last_status
        self.channels = list(channels)
        self.bucket = bucket          # None = no bucket, '' = bucket without a policy, else its policy
        self.role = role
        self.deny_pass_role = deny_pass_role
        self.role_delay = role_delay  # how many times Config refuses the new role
        self.deny_delivery = deny_delivery
        self.writes = []

    def client(self, name, **_):
        return getattr(self, name)()

    # AWS Config
    def config(aws):
        class Config:
            def describe_configuration_recorders(self):
                return {'ConfigurationRecorders': aws.recorders}

            def describe_configuration_recorder_status(self, ConfigurationRecorderNames):
                return {'ConfigurationRecordersStatus': [
                    {'name': r['name'], 'recording': aws.recording, 'lastStatus': aws.last_status,
                     'lastErrorCode': 'AccessDenied'} for r in aws.recorders]}

            def describe_delivery_channels(self):
                return {'DeliveryChannels': aws.channels}

            def put_configuration_recorder(self, ConfigurationRecorder):
                if aws.deny_pass_role:
                    raise ClientError('AccessDeniedException', 'not authorized to perform: iam:PassRole')
                if not aws.role:
                    raise ClientError('InvalidRoleException', 'no such role')
                if aws.role_delay:
                    aws.role_delay -= 1
                    raise ClientError('InvalidRoleException', 'role not ready')
                aws.writes.append('put_configuration_recorder')
                aws.recorders = [ConfigurationRecorder]
                aws.recording = False

            def put_delivery_channel(self, DeliveryChannel):
                if aws.deny_delivery or aws.bucket in (None, ''):
                    raise ClientError('InsufficientDeliveryPolicyException', 'cannot write to the bucket')
                aws.writes.append('put_delivery_channel')
                aws.channels = [DeliveryChannel]

            def start_configuration_recorder(self, ConfigurationRecorderName):
                aws.writes.append('start_configuration_recorder')
                aws.recording = True
        return Config()

    def iam(aws):
        class Iam:
            exceptions = types.SimpleNamespace(NoSuchEntityException=NoSuchEntity)

            def get_role(self, RoleName):
                if not aws.role:
                    raise NoSuchEntity('NoSuchEntity')
                return {'Role': {'RoleName': RoleName}}

            def create_service_linked_role(self, AWSServiceName):
                aws.writes.append(f'create_service_linked_role {AWSServiceName}')
                aws.role = True
        return Iam()

    def s3(aws):
        class S3:
            def head_bucket(self, Bucket, ExpectedBucketOwner):
                if aws.bucket is None:
                    raise ClientError('404', 'Not Found')

            def get_bucket_policy(self, Bucket, ExpectedBucketOwner):
                if not aws.bucket:
                    raise ClientError('NoSuchBucketPolicy')
                return {'Policy': aws.bucket}

            def create_bucket(self, Bucket):
                aws.writes.append(f'create_bucket {Bucket}')
                aws.bucket = ''

            def put_public_access_block(self, Bucket, PublicAccessBlockConfiguration):
                assert all(PublicAccessBlockConfiguration.values())
                aws.writes.append('put_public_access_block')

            def put_bucket_policy(self, Bucket, Policy):
                aws.writes.append('put_bucket_policy')
                aws.bucket = Policy
        return S3()


def load_lambda(aws):
    """The Lambda's code, importing the fake AWS."""
    boto3 = types.ModuleType('boto3')
    boto3.client = aws.client
    botocore = types.ModuleType('botocore')
    exceptions = types.ModuleType('botocore.exceptions')
    exceptions.ClientError = ClientError
    sys.modules.update({'boto3': boto3, 'botocore': botocore, 'botocore.exceptions': exceptions})
    namespace = {}
    exec(resources['SecurityEnablementFunction']['Properties']['Code']['ZipFile'], namespace)
    namespace['time'].sleep = lambda seconds: None
    namespace['print'] = lambda *args, **kwargs: None
    return namespace


def run(aws, request_type='Create', enable='true'):
    """Run the handler with only Config asked for; returns the result it reports."""
    namespace = load_lambda(aws)
    sent = {}
    namespace['send_response'] = lambda event, context, status, reason='', data={}: sent.update(
        status=status, results=(data or {}).get('Results', ''))
    off = {name: 'false' for name in
           ('EnableSecurityHub', 'EnableGuardDuty', 'EnableInspector', 'EnableAccessAnalyzer')}
    event = {'RequestType': request_type, 'ResourceProperties': {**off, 'EnableConfigRecorder': enable}}
    context = types.SimpleNamespace(
        invoked_function_arn=f'arn:aws:lambda:us-east-1:{ACCOUNT}:function:x', log_stream_name='stream')
    namespace['handler'](event, context)
    return sent


def config_result(sent):
    return sent['results'].split(', ')[-1]


# ── the Config step ──
aws = Aws()
sent = run(aws)
check('no recorder: it makes the role, bucket, recorder and channel, then starts it', aws.writes == [
    f'create_bucket {BUCKET}', 'put_public_access_block', 'put_bucket_policy',
    'create_service_linked_role config.amazonaws.com',
    'put_configuration_recorder', 'put_delivery_channel', 'start_configuration_recorder'])
check('no recorder: reports OK, and the stack succeeds', (config_result(sent), sent['status']) == ('Config:OK', 'SUCCESS'))
check('no recorder: it records with the service-linked role',
      aws.recorders[0]['roleARN'] == SLR and aws.recorders[0]['name'] == 'default')
check('no recorder: the channel delivers to the Config bucket', aws.channels[0]['s3BucketName'] == BUCKET)
policy = yaml.safe_load(aws.bucket)
allows = [s for s in policy['Statement'] if s['Effect'] == 'Allow']
check('new bucket: only AWS Config for this account may use it', all(
    s['Principal'] == {'Service': 'config.amazonaws.com'}
    and s['Condition']['StringEquals']['AWS:SourceAccount'] == ACCOUNT for s in allows))
check('new bucket: plain HTTP is refused', any(
    s['Effect'] == 'Deny' and s['Condition'] == {'Bool': {'aws:SecureTransport': 'false'}}
    for s in policy['Statement']))

aws = Aws(role=True, role_delay=2)
check('a role made a moment ago: it tries again', config_result(run(aws)) == 'Config:OK')

theirs = {'name': 'their-recorder', 'roleARN': 'arn:aws:iam::123456789012:role/their-role'}
aws = Aws(recorders=[theirs], channels=[{'name': 'their-channel', 's3BucketName': 'their-bucket'}],
          bucket='their policy', role=True)
sent = run(aws)
check('a recorder is already there: nothing is changed', aws.writes == [] and aws.recorders == [theirs])
check('a recorder is already there and recording: reports OK', config_result(sent) == 'Config:OK')

aws = Aws(recorders=[theirs], recording=False, role=True)
sent = run(aws)
check('a recorder is there but stopped: it stays stopped', aws.writes == [] and aws.recording is False)
check('a recorder is there but stopped: reports WARN, and the stack succeeds',
      (config_result(sent), sent['status']) == ('Config:WARN', 'SUCCESS'))

aws = Aws(recorders=[theirs], last_status='Failure', role=True)
check('a recorder is there but failing: reports WARN', config_result(run(aws)) == 'Config:WARN' and aws.writes == [])

aws = Aws(bucket='an older policy', role=True)
sent = run(aws)
check('the bucket is already there: its policy is left as it is',
      aws.bucket == 'an older policy' and 'put_bucket_policy' not in aws.writes
      and not any(w.startswith('create_bucket') for w in aws.writes))
check('the bucket is already there: the recorder is still made', config_result(sent) == 'Config:OK')

aws = Aws(channels=[{'name': 'their-channel', 's3BucketName': 'their-bucket'}], role=True)
sent = run(aws)
check('a delivery channel is already there: it is kept, and no bucket is made',
      aws.channels[0]['name'] == 'their-channel' and aws.writes == [
          'put_configuration_recorder', 'start_configuration_recorder'])

aws = Aws(role=True, deny_pass_role=True)
sent = run(aws)
check('the recorder is refused: reports WARN, not OK', config_result(sent) == 'Config:WARN')
check('the recorder is refused: the stack still succeeds', sent['status'] == 'SUCCESS')

aws = Aws(role=True, deny_delivery=True)
check('the delivery channel is refused: reports WARN', config_result(run(aws)) == 'Config:WARN')

aws = Aws()
sent = run(aws, enable='false')
check('Config set to false: nothing is touched', aws.writes == [] and config_result(sent) == 'Config:SKIPPED')

aws = Aws(recorders=[theirs], role=True)
sent = run(aws, request_type='Delete')
check('stack delete: nothing is touched', aws.writes == [] and aws.recorders == [theirs] and sent['status'] == 'SUCCESS')
