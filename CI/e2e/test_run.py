"""Regression tests for the local E2E runner."""
import tempfile
import unittest
from unittest.mock import Mock, patch

import run


class ReplayTests(unittest.TestCase):
    clip = [{'type': 4, 'timestamp': 1}, {'type': 2, 'timestamp': 1}, {'type': 3, 'timestamp': 2}]
    stream = [{'type': 4, 'timestamp': 2}, {'type': 2, 'timestamp': 2}, {'type': 3, 'timestamp': 3}]

    def test_explicit_gallery_must_exist_before_login(self):
        with tempfile.TemporaryDirectory() as directory:
            args = ['run.py', '--base', 'http://localhost', '--email', 'test', '--password', 'pass',
                    '--gallery', directory, '--out', directory]
            with patch('sys.argv', args), patch('sys.stderr') as errors, \
                    patch.object(run, 'Api', side_effect=AssertionError('unexpected login')) as api, \
                    self.assertRaises(SystemExit) as stopped:
                run.main()
            api.assert_not_called()
            self.assertEqual(stopped.exception.code, 2)
            self.assertIn('events.json', str(errors.write.call_args))

    def test_stream_starts_at_the_boundary_of_the_exact_issue_clip(self):
        merged = self.clip + self.stream
        self.assertEqual(self.stream, run.streamed_events(merged, self.clip))
        # A session with multiple snapshots can still be missing its issue clip.
        later = [{'type': 4, 'timestamp': 3}, {'type': 2, 'timestamp': 3}]
        self.assertEqual([], run.streamed_events(self.stream + later, self.clip))
        other = self.clip[:-1] + [dict(self.clip[-1], data={'source': 2})]
        self.assertEqual([], run.streamed_events(merged, other))
        self.assertEqual([], run.streamed_events(merged, self.clip[:-1]))

    def test_resize_duplicate_or_incomplete_upload_is_not_a_later_recording(self):
        resized = self.clip + self.stream[:2]
        self.assertEqual([], run.streamed_events(resized, resized))
        self.assertEqual([], run.streamed_events(self.clip * 2, self.clip))
        self.assertEqual([], run.streamed_events(self.clip + self.stream[1:], self.clip))
        self.assertFalse(run.is_rrweb([self.clip[0], self.clip[2], self.clip[1]]))


class SnapshotTests(unittest.TestCase):
    def test_only_the_scripts_sessions_spans_and_issues_are_counted(self):
        identity = {'key': 'service.instance.id', 'value': 'mine'}
        span = {'scopeName': 'traceway-ios', 'spanId': 'one'}
        log = {'resourceAttributes': {'service.instance.id': 'mine'},
               'logAttributes': {'event.name': 'exception', 'traceway.exception.id': 'issue'}}

        def page(path, since, extra=None):
            filters = (extra or {}).get('attributeFilters')
            if path == '/api/logs':
                self.assertEqual(filters, [dict(identity, scope='resource')])
                return [log]
            if path == '/api/sessions':
                self.assertEqual(filters, [identity])
                return [{'id': 'session', 'attributes': {'service.instance.id': 'mine'}}]
            if path == '/api/spans/search':
                self.assertEqual(filters, [{'key': 'session.id', 'value': 'session'}])
                return [span]  # The API omits attributes from search rows.
            self.assertEqual(path, '/api/exception-stack-traces')
            return [{'exceptionHash': 'other'}, {'exceptionHash': 'matched'}]

        api = Mock(page=page)
        api.call.return_value = (200, {'exception': {'exceptionHash': 'matched'}})
        names, spans, issues, sessions = run.snapshot(api, None, 'mine')
        api.call.assert_called_once_with('POST', '/api/exception-stack-traces/by-id/issue', {})
        self.assertEqual(names['exception'], [log])
        self.assertEqual(spans, [span])
        self.assertEqual(issues, [{'exceptionHash': 'matched'}])
        self.assertEqual([s['id'] for s in sessions], ['session'])


class MetricScopeTests(unittest.TestCase):
    def test_back_to_back_runs_do_not_share_minute_buckets(self):
        def filter_for(minute):
            queries = []

            def reply(method, path, body=None):
                if path == '/api/dashboards':
                    return 200, {'dashboards': [{'id': 1, 'templateKey': 'mobile-performance'}]}
                if path == '/api/dashboards/1':
                    return 200, {'widgets': [{'title': 'Sessions', 'config': {
                        'sources': [{'name': 'app.session', 'aggregation': 'sum'}]}}]}
                self.assertEqual(path, '/api/metrics/query')
                queries.extend(body['queries'])
                return 200, {'results': [{'series': {}}]}

            start = run.datetime.datetime(2026, 1, 1, 10, minute, 5, tzinfo=run.datetime.timezone.utc)
            with patch.object(run.time, 'sleep'), patch('builtins.print'):
                run.check_metrics(Mock(call=reply), start, Mock())
            self.assertEqual(sum(q['name'] == 'app.session' for q in queries), 2)  # includes the widget
            slots = {q.get('tagFilters', {}).get('custom.e2e_slot') for q in queries}
            self.assertEqual(len(slots), 1)
            self.assertNotIn(None, slots)
            return slots.pop()

        self.assertNotEqual(filter_for(1), filter_for(3))


class ConfigCleanupTests(unittest.TestCase):
    def test_startup_failure_leaves_existing_rules_alone(self):
        project = {'id': 'p', 'name': 'Test', 'framework': 'ios', 'token': 'token'}
        existing = {'id': 42, 'name': 'existing project rule'}
        replies = {
            '/api/login': {'token': 'session', 'projects': [project]},
            '/api/projects': [project],
            '/api/sdk-config/rules': {'data': [existing]},
        }
        calls = []

        def call(method, path, *args, **kwargs):
            calls.append((method, path))
            return 200, replies.get(path)

        with tempfile.TemporaryDirectory() as out:
            args = ['run.py', '--base', 'http://localhost', '--email', 'test', '--password', 'pass',
                    '--project', 'Test', '--out', out]
            with patch.object(run.Api, 'call', side_effect=call), patch('sys.argv', args), \
                    patch.object(run.subprocess, 'run', side_effect=OSError('aborted')), self.assertRaisesRegex(OSError, 'aborted'):
                run.main()
        self.assertFalse([path for method, path in calls if method == 'DELETE'])

    def test_cleanup_removes_only_successful_creations_still_outstanding(self):
        api = run.Api.__new__(run.Api)
        api.pending_deletes = set()
        api.call = Mock(side_effect=[(201, {'id': 1}), (201, {'id': 2}), (409, {'id': 42}),
                                     (204, None), (200, None)])
        api.create_config('rules', {})
        api.create_config('captures', {})
        api.create_config('rules', {})
        with self.assertRaises(ValueError):
            api.remove_config('/api/sdk-config/rules/42')
        api.remove_config('/api/sdk-config/captures/2')
        check = Mock()
        api.cleanup(check)
        api.cleanup(check)
        check.assert_called_once_with(True, 'cleaned up /api/sdk-config/rules/1', '200')
        self.assertEqual(api.pending_deletes, set())


if __name__ == '__main__':
    unittest.main()
